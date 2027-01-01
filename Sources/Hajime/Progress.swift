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
        case skipped, running
        /// At least one request from this step finished setup and still needs an answer.
        /// Snapshots and replay reflect the last answer as soon as it is accepted.
        /// After a background budget expires, ``continuing`` takes precedence.
        case waiting
        case continuing, succeeded
        case failed(Failure)
        case cancelled
        /// True for skips, success, failure or cancellation.
        public var isTerminal: Bool {
            switch self {
            case .running, .waiting, .continuing: false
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
        if ended {
            sender.finish()
        } else {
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
    private var waiting: [UUID: [ObjectIdentifier: any AnswerStatus]] = [:]
    private let updates = Updates<StepProgress>()
    private let countRevision = Revision()
    private var snapshotRevision: Revision?
    private var count = 0

    var stepCount: Int {
        _ = countRevision.value
        return count
    }

    func discover(_ instructions: [Instruction]) {
        count += instructions.operations.count
        countRevision.publish()
    }

    // Answer acceptance can precede the request task's return to the main actor.
    // Read the channels directly, without invoking observers from a getter.
    private func snapshot(forReplay: Bool) -> [StepProgress] {
        order.compactMap { id in
            guard let step = latest[id] else { return nil }
            guard let requests = waiting[id] else { return step }
            let phase: StepProgress.Phase
            if active[id]?.released == true {
                phase = .continuing
            } else if !requests.values.contains(where: \.isOpen) {
                phase = .running
            } else {
                return step
            }

            let current = StepProgress(id: id, name: step.name, phase: phase, isNonFatalFailure: false)
            // Advance existing streams before registering a new one. The
            // request task still notifies Observation before cleanup.
            if forReplay { record(current) }
            return current
        }
    }

    var observedSnapshot: [StepProgress] {
        if snapshotRevision == nil { snapshotRevision = Revision() }
        _ = snapshotRevision?.value
        return snapshot(forReplay: false)
    }

    func stream() -> AsyncStream<StepProgress> {
        updates.stream(replaying: snapshot(forReplay: true))
    }

    private func record(_ step: StepProgress) {
        // Replay may already have sent this transition.
        let prior = latest.updateValue(step, forKey: step.id)
        switch (prior?.phase, step.phase) {
        case (nil, _): order.append(step.id)
        case (.running, .running), (.continuing, .continuing): return
        default: break
        }
        updates.send(step)
    }

    func report(_ id: UUID, _ name: String, _ phase: StepProgress.Phase, nonFatal: Bool = false) {
        if phase.isTerminal {
            active[id] = nil
            waiting[id] = nil
        }
        record(StepProgress(id: id, name: name, phase: phase, isNonFatalFailure: nonFatal))
        snapshotRevision?.publish()
    }

    func begin(_ id: UUID, _ name: String, _ budget: Budget?) {
        report(id, name, .running)
        guard let budget else { return }
        if budget.released { report(id, name, .continuing) } else { active[id] = budget }
    }

    private func stepForRequest(_ id: UUID) -> StepProgress? {
        // The request can reach the main actor before the budget's timer.
        if let budget = active[id], budget.released {
            released(budget)
            return nil
        }
        // An inherited task can outlive the step that started it.
        guard let step = latest[id] else { return nil }
        switch step.phase {
        case .running, .waiting: return step
        default: return nil
        }
    }

    func beginWaiting(_ id: UUID, for request: any AnswerStatus) {
        guard let step = stepForRequest(id) else { return }
        // A new wait can begin before the previous answer has been consumed.
        finishWaitIfAnswered(step)
        waiting[id, default: [:]][ObjectIdentifier(request)] = request
        if waiting[id]?.count == 1 { report(id, step.name, .waiting) }
    }

    func endWaiting(_ id: UUID, for request: any AnswerStatus) {
        guard waiting[id]?.removeValue(forKey: ObjectIdentifier(request)) != nil,
              let step = stepForRequest(id) else { return }
        finishWaitIfAnswered(step)
    }

    private func finishWaitIfAnswered(_ step: StepProgress) {
        guard let requests = waiting[step.id], !requests.values.contains(where: \.isOpen) else { return }
        waiting[step.id] = nil
        report(step.id, step.name, .running)
    }

    func released(_ budget: Budget) {
        for (id, group) in active where group === budget {
            active[id] = nil
            waiting[id] = nil
            report(id, latest[id]!.name, .continuing)
        }
    }

    func finish() { updates.finish() }
}

extension Array where Element == Instruction {
    var operations: [Operation] {
        flatMap { node -> [Operation] in
            switch node {
            case .step(let op): [op]
            case .parallel(let branches): branches.operations
            case .background(_, let group): group.operations
            case .awaiting: []
            }
        }
    }
}

extension Execution {
    /// Discovered declarations, including skips. May increase upon resumption.
    public var stepCount: Int { node.progress.stepCount }

    /// Each subscriber receives latest reached phases, followed by live transitions.
    public var progress: AsyncStream<StepProgress> { node.progress.stream() }
}

extension Execution where Definition: Resident {
    /// An observable snapshot of the latest phase of each reported startup step.
    ///
    /// Entries follow the same first-report order as ``progress`` replay.
    /// Background steps can keep updating after ``isReady`` becomes true.
    public var startupProgress: [StepProgress] { node.progress.observedSnapshot }
}
