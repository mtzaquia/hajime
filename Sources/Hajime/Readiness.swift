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

/// Registration, delivery and cancellation serialize with hierarchy changes.
@MainActor final class Waiters {
    typealias Deadline = ContinuousClock.Instant
    typealias Target = (queue: Waiters, key: ObjectIdentifier?)

    // Register the same reader with every parent. Whichever wakes it first
    // removes all registrations before resuming the continuation.
    @MainActor private final class Waiter {
        let id = UUID()
        let targets: [Target]
        let deadline: Deadline?
        var continuation: CheckedContinuation<Void, any Error>?

        init(_ targets: [Target], until deadline: Deadline?) {
            self.targets = targets
            self.deadline = deadline
        }

        func resume(throwing error: (any Error)? = nil) {
            guard let continuation else { return }
            self.continuation = nil
            for (queue, key) in targets {
                queue.waiting[key]?.removeValue(forKey: id)
                if queue.waiting[key]?.isEmpty == true { queue.waiting[key] = nil }
            }
            if let deadline, deadline <= .now {
                continuation.resume(throwing: Timeout())
            } else if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }

    // A nil key identifies readers of this execution. Child types have
    // independent buckets so a transition only visits the affected readers.
    private var waiting: [ObjectIdentifier?: [UUID: Waiter]] = [:]

    func wait(until deadline: Deadline? = nil) async throws {
        try await Self.wait(for: [(self, nil)], until: deadline)
    }

    static func wait(for targets: [Target], until deadline: Deadline?) async throws {
        if let deadline, deadline <= .now { throw Timeout() }
        let reader = Waiter(targets, until: deadline)
        let alarm = Task {
            let warning = Deadline.now.advanced(by: .seconds(5))
            if let deadline, deadline <= warning {
                try await Task.sleep(until: deadline, clock: .continuous)
            } else {
                try await Task.sleep(until: warning, clock: .continuous)
                guard reader.continuation != nil else { return }
                Logger(subsystem: "eu.lelfe.hajime", category: "wait").warning(
                    "Still waiting for execution after 5s")
                guard let deadline else { return }
                try await Task.sleep(until: deadline, clock: .continuous)
            }
            reader.resume(throwing: Timeout())
        }
        defer { alarm.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    reader.continuation = continuation
                    for (queue, key) in targets {
                        queue.waiting[key, default: [:]][reader.id] = reader
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    reader.resume(throwing: CancellationReason.reader)
                }
            }
        } catch {
            // Cancellation removal hops to the main actor. A synchronous stop
            // can wake the same waiter before that removal runs.
            if Task.isCancelled { throw CancellationReason.reader }
            throw error
        }
    }

    func wakeOnStop(resident: Bool) {
        // Commit the parent stop before an observer can delay the reader.
        // Exact readiness observes its own outcome. Value readers wait for teardown.
        for case let key? in waiting.keys { wake(key, throwing: .parentStopped) }
        if resident { wake() }
    }

    func wake(_ key: ObjectIdentifier? = nil, throwing reason: CancellationReason? = nil) {
        guard let readers = waiting.removeValue(forKey: key) else { return }
        for waiter in readers.values { waiter.resume(throwing: reason) }
    }
}

extension Outcome {
    var error: (any Error)? {
        switch self {
        case .finished: nil
        case .failed(let failure): failure.error
        case .cancelled(let cause): cause
        }
    }
}

extension CycleNode {
    func checkWait() throws {
        if Task.isCancelled { throw CancellationReason.reader }
        if predecessorContainsCaller { throw DependencyCycle() }
        // A stopping execution joins every descendant before publishing its value.
        if closed && containsCaller { throw DependencyCycle() }
        if let caller = ExecutionOwner.current, caller.id == id, caller.blocks {
            throw DependencyCycle()
        }
    }
}

extension Execution {
    /// Wait for this exact resident. Replacement ends this wait.
    public func ready(timeout: Duration? = nil) async throws where Definition: Resident {
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        while true {
            if Task.isCancelled { throw CancellationReason.reader }
            if isReady { return }
            if let error = outcome?.error { throw error }
            try node.checkWait()
            try await node.waiters.wait(until: deadline)
        }
    }

    /// Wait for a ready direct resident child of this type.
    ///
    /// The wait spans missing, failed, stopped and replaced attempts. The app
    /// starts each attempt. To observe one attempt's failure, call `ready()`
    /// on the handle returned by `spawn`.
    ///
    /// Returns immediately if the current child is ready. The returned handle
    /// stays bound to that attempt. For a synchronous lookup during startup,
    /// use `parent[current: Child.self]`.
    ///
    /// The optional deadline spans all attempts. Expiry throws `Timeout`.
    /// Cancelling the reader throws `CancellationReason.reader`. Closing the
    /// parent throws `CancellationReason.parentStopped`. A detected self-wait
    /// throws `DependencyCycle`.
    public subscript<C: Resident>(ready type: C.Type, timeout duration: Duration? = nil) -> Execution<C> {
        get async throws {
            try await Hajime.ready((self, type), timeout: duration)
        }
    }

    /// Identify a child for `Hajime.ready` or an event's `handle(when:)`.
    /// The group resolves all its children together.
    @_disfavoredOverload
    public subscript<C: Resident>(ready type: C.Type) -> (Execution<Definition>, C.Type) {
        (self, type)
    }
}

extension CycleNode {
    fileprivate func readyChild<C: Resident>(_ type: C.Type) throws -> Execution<C>? {
        if closed { throw CancellationReason.parentStopped }
        if let child = currentChildren[ObjectIdentifier(type)]?.handle as? Execution<C> {
            if child.isReady { return child }
            // A stopping child can still be joining the caller's cleanup.
            try child.node.checkWait()
        }
        if predecessorContainsCaller { throw DependencyCycle() }
        return nil
    }
}

extension Hajime {
    /// Wait until every selected resident is ready in the same main-actor turn.
    ///
    /// Pass each parent's `[ready:]` lookup directly, even across different
    /// roots. Results follow argument order. One timeout spans all attempts.
    /// A failed or replaced child can be retried by its owner. Closing any
    /// parent ends the wait with `CancellationReason.parentStopped`.
    ///
    /// Returned executions can be replaced during a subsequent suspension.
    @MainActor public static func ready<each Parent: Cycle, each Child: Resident>(
        _ dependencies: repeat (Execution<each Parent>, (each Child).Type),
        timeout: Duration? = nil
    ) async throws -> sending (repeat Execution<each Child>) {
        try await resolve(repeat ((each dependencies).0.node, (each dependencies).1), timeout: timeout)
    }

    // A suspended event must not keep its dependency's external root token alive.
    @MainActor static func resolve<each Child: Resident>(
        _ dependencies: repeat (CycleNode, (each Child).Type),
        timeout: Duration? = nil
    ) async throws -> sending (repeat Execution<each Child>) {
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        while true {
            if Task.isCancelled { throw CancellationReason.reader }
            // Release partial matches before suspending. A child may stop
            // while another is missing, without waking this reader.
            do {
                let matches = (repeat try (each dependencies).0.readyChild((each dependencies).1))
                var allReady = true
                for match in repeat each matches {
                    if match == nil { allReady = false }
                }
                if allReady { return (repeat (each matches)!) }
            }

            // Even a ready dependency's parent may stop during the wait.
            var targets: [Waiters.Target] = []
            for (parent, type) in repeat each dependencies {
                targets.append((parent.waiters, ObjectIdentifier(type)))
            }
            try await Waiters.wait(for: targets, until: deadline)
            // A wakeup is only a hint. The final check must still fit the budget.
            if Task.isCancelled { throw CancellationReason.reader }
            if let deadline, deadline <= .now { throw Timeout() }
        }
    }
}

extension Execution where Definition: Ephemeral {
    /// Wait for the result after cleanup. Cancelling this reader leaves the execution alone.
    public var value: Definition.Body.Output {
        get async throws {
            while !isTerminal {
                try node.checkWait()
                try await node.waiters.wait()
            }
            if Task.isCancelled { throw CancellationReason.reader }
            if let error = outcome?.error { throw error }
            return node.output! as! Definition.Body.Output
        }
    }
}
