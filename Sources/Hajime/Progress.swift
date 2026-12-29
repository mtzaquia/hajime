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
import Observation

/// Latest phase of one occurrence of a named operation, local to its execution.
public struct StepProgress: Identifiable, Sendable {
    public enum Phase: Sendable {
        case skipped, running, continuing, succeeded, failed(Failure), cancelled
        /// True for skips, success, failure or cancellation. Continuing work is still active.
        public var isTerminal: Bool {
            switch self {
            case .running, .continuing: false
            default: true
            }
        }
    }

    /// Stable across updates for this occurrence, even when step names repeat.
    public let id: UUID
    /// The diagnostic step name. Avoid user data.
    public let name: String
    public let phase: Phase
    /// A failure after its group released readiness. Preserved during replay.
    public let isNonFatalFailure: Bool
}

@MainActor final class Updates<Element: Sendable> {
    private var subscribers: [UUID: AsyncStream<Element>.Continuation] = [:]
    private var ended = false

    func stream(replaying values: [Element]) -> AsyncStream<Element> {
        let (stream, sender) = AsyncStream<Element>.makeStream()
        for value in values { sender.yield(value) }
        if ended { sender.finish() }
        else {
            let id = UUID()
            subscribers[id] = sender
            sender.onTermination = { [weak self] _ in
                Task { @MainActor in self?.subscribers[id] = nil }
            }
        }
        return stream
    }

    func send(_ value: Element) {
        for sender in subscribers.values { sender.yield(value) }
    }

    func finish() {
        ended = true
        for sender in subscribers.values { sender.finish() }
        subscribers.removeAll()
    }
}

@MainActor final class ProgressFeed {
    private var order: [UUID] = []
    private var latest: [UUID: StepProgress] = [:]
    private var active: [UUID: Budget] = [:]
    private let updates = Updates<StepProgress>()
    private let revision = Revision()
    private var count = 0

    var stepCount: Int { _ = revision.value; return count }

    func discover(_ instructions: [Instruction]) {
        count += instructions.operations.count
        revision.publish()
    }

    func stream() -> AsyncStream<StepProgress> {
        updates.stream(replaying: order.compactMap { latest[$0] })
    }

    func report(_ id: UUID, _ name: String, _ phase: StepProgress.Phase, nonFatal: Bool = false) {
        let step = StepProgress(id: id, name: name, phase: phase, isNonFatalFailure: nonFatal)
        if latest.updateValue(step, forKey: id) == nil { order.append(id) }
        if phase.isTerminal { active[id] = nil }
        updates.send(step)
    }

    func isSkipped(_ id: UUID) -> Bool {
        if case .skipped = latest[id]?.phase { return true }
        return false
    }

    func begin(_ id: UUID, _ name: String, _ budget: Budget?) {
        report(id, name, .running)
        guard let budget else { return }
        if budget.released { report(id, name, .continuing) }
        else { active[id] = budget }
    }

    func released(_ budget: Budget) {
        for (id, group) in active where group === budget {
            report(id, latest[id]!.name, .continuing)
            active[id] = nil
        }
    }

    func finish() { updates.finish() }
}

extension Array where Element == Instruction {
    var operations: [Operation] {
        flatMap { node -> [Operation] in
            switch node {
            case .step(let op): [op]
            case .parallel(let branches): branches.flatMap(\.operations)
            case .background(_, let group): group.operations
            case .awaiting: []
            }
        }
    }
}

extension Hajime {
    /// Discovered declarations, including skips. May increase upon resumption.
    public var stepCount: Int { node.progress.stepCount }

    /// Each subscriber receives latest reached phases, followed by live transitions.
    public var progress: AsyncStream<StepProgress> { node.progress.stream() }
}
