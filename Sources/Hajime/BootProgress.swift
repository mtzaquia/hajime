//
//  Copyright (c) 2026 @mtzaquia
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

import Foundation
import os

/// The latest execution phase emitted for one boot-step occurrence.
///
/// A bootstrap emits the same step ID as its phase changes. Consumers can keep
/// only the latest value for each ID to render current progress, or retain every
/// value to build an execution timeline. Distinct declarations keep separate IDs even with identical names.
public struct BootProgress: Identifiable, Sendable {
    /// An opaque identity for one step occurrence in a bootstrap plan.
    public struct ID: Hashable, Sendable {
        static let unassigned = ID()
        fileprivate let rawValue: UUID

        init() {
            rawValue = UUID()
        }
    }

    /// The execution phase of a boot step.
    public enum Phase: Sendable {
        /// A per-run condition declined the step before any work began.
        case skipped

        /// The step has started.
        case running

        /// The step remains active after releasing application readiness.
        case continuing

        /// The operation succeeded.
        case succeeded

        /// The step ended with its retained failure.
        case failed(Hajime.Failure)

        /// The step returned after cancellation or reported Swift or Hajime cancellation.
        case cancelled

        /// Whether this step has reached its final phase for the attempt.
        ///
        /// Skips, successes, failures and cancellations are terminal.
        /// A step in ``continuing`` is still active after releasing readiness.
        public var isTerminal: Bool {
            switch self {
            case .skipped, .succeeded, .failed, .cancelled: true
            case .running, .continuing: false
            }
        }
    }

    /// The stable identity of the step occurrence.
    public let id: ID

    /// The one-based execution number within this lifetime.
    public let attempt: UInt64

    /// The developer-authored diagnostic name of the step.
    public let name: String

    /// The latest phase reached by the step.
    public let phase: Phase

    /// Whether this event reports a failure after the group released readiness.
    ///
    /// Only a contained `.failed` event returns `true`. The classification
    /// survives replay even if the subscriber missed `.continuing`.
    public let isNonFatalFailure: Bool

    init(
        id: ID,
        attempt: UInt64,
        name: String,
        phase: Phase,
        isNonFatalFailure: Bool = false
    ) {
        self.id = id
        self.attempt = attempt
        self.name = name
        self.phase = phase
        self.isNonFatalFailure = isNonFatalFailure
    }
}

extension Hajime {
    /// A step failure that allowed the plan to continue.
    public struct StepFailure: Sendable {
        /// The failing occurrence, even if several steps share a name.
        public let stepID: BootProgress.ID
        /// The one-based run number.
        public let attempt: UInt64
        /// The diagnostic step name.
        public let name: String
        /// The original error and its diagnostic type.
        public let failure: Hajime.Failure
    }
}

// The run retains this feed until the last step returns, even if Bootstrap goes away.
final class BootProgressFeed: Sendable {
    private struct Storage {
        var attempt: UInt64 = 0
        var latest: [BootProgress.ID: BootProgress] = [:]
        var order: [BootProgress.ID] = []
        var failures: [Hajime.StepFailure] = []
        var finished = false
        var subscribers: [UUID: (since: UInt64, stream: AsyncStream<BootProgress>.Continuation)] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: Storage())

    deinit { finish() }

    func finish() {
        let subscribers = lock.withLock { storage in
            storage.finished = true
            defer { storage.subscribers.removeAll() }
            return storage.subscribers.values
        }
        for subscriber in subscribers { subscriber.stream.finish() }
    }

    var failures: [Hajime.StepFailure] { lock.withLock { $0.failures } }
    var subscriberCount: Int { lock.withLock { $0.subscribers.count } }
    func reset(attempt: UInt64) -> [BootProgress.ID: BootProgress] {
        lock.withLock {
            let previous = $0.latest
            $0.attempt = attempt
            $0.latest = [:]
            $0.order.removeAll(keepingCapacity: true)
            $0.failures.removeAll(keepingCapacity: true)
            return previous
        }
    }

    func subscribe() -> AsyncStream<BootProgress> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: BootProgress.self)
        continuation.onTermination = { [weak self] _ in
            _ = self?.lock.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        let finished = lock.withLock { storage in
            for id in storage.order {
                if let progress = storage.latest[id] { continuation.yield(progress) }
            }
            if !storage.finished { storage.subscribers[id] = (storage.attempt, continuation) }
            return storage.finished
        }
        if finished { continuation.finish() }
        return stream
    }

    func publish(_ progress: BootProgress) {
        lock.withLock { storage in
            if progress.attempt == storage.attempt {
                if storage.latest.updateValue(progress, forKey: progress.id) == nil {
                    storage.order.append(progress.id)
                }
                if progress.isNonFatalFailure, case .failed(let failure) = progress.phase {
                    storage.failures.append(.init(
                        stepID: progress.id, attempt: progress.attempt,
                        name: progress.name, failure: failure
                    ))
                }
            }
            // Existing subscribers still get the terminal event during teardown.
            for subscriber in storage.subscribers.values where subscriber.since <= progress.attempt {
                subscriber.stream.yield(progress)
            }
        }
    }
}
