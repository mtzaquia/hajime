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
import os

enum Phase {
    case initializing, running, awaiting, ready
    case stopping(Outcome)
    case ended(Outcome)

    var outcome: Outcome? {
        switch self {
        case .stopping(let outcome), .ended(let outcome): outcome
        default: nil
        }
    }
    var isTerminal: Bool { if case .ended = self { true } else { false } }
}

// Publish after committing the change. A synchronous observer can immediately
// stop or replace the execution, including from its own state callback.
@MainActor @Observable final class Revision {
    private(set) var value: UInt = 0
    func publish() {
        let next = value &+ 1
        value = next
    }
}

@MainActor final class CycleNode {
    struct Child {
        let node: CycleNode
        let handle: any Sendable
    }

    var requests: [ObjectIdentifier: Handler] = [:]
    var events: [ObjectIdentifier: EventHandler] = [:]
    var incoming: [any Sendable] = []
    var inbox: [QueuedEvent] = []
    var visitedMatchers: Set<UUID> = []
    var routing = false
    var draining = false
    let waiters = Waiters()
    let progress = ProgressFeed()
    var failures: [ObjectIdentifier: any Error] = [:]
    var publishState: ((Phase) -> Void)?
    nonisolated let timing: Timing
    nonisolated var id: UUID { timing.info.id }
    var executionSpan: Span?
    var definitionType: ObjectIdentifier { timing.info.definitionType }
    let resident: Bool
    weak var parent: CycleNode?

    // Retain stopping children for teardown. Only the newest registration
    // of each type participates in lookup.
    private var currentChildren: [ObjectIdentifier: Child] = [:]
    private(set) var children: [Child] = []
    private let membership = Revision()
    private let status = Revision()
    private var cleanup: (@Sendable (Outcome) async -> Void)?
    private(set) var phase: Phase
    private(set) var teardown: Task<Void, Never>?
    private var predecessor: CycleNode?
    private lazy var admission = Waiters()
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var pendingRequests: [UUID: (withdraw: (any Error) -> Void, join: () async -> Void)] = [:]
    var suspension: Suspension?
    private lazy var acceptance = Revision()
    private var accepted = false
    var output: (any Sendable)?

    init<C: Cycle>(
        _ definition: C, resident: Bool, parent: CycleNode? = nil, instrumentation: Instrumentation? = nil
    ) {
        timing = Timing(
            info: ExecutionInfo(definition, parentID: parent?.id),
            configuration: instrumentation ?? parent?.timing.configuration ?? .automatic
        )
        self.parent = parent
        self.resident = resident
        phase = resident ? .initializing : .running
        cleanup = { await definition.onStop($0) }
    }

    var observedPhase: Phase {
        _ = status.value
        return phase
    }

    var hasAcceptedAnswer: Bool {
        _ = acceptance.value
        return accepted
    }

    func offer(_ event: any Sendable) -> Bool {
        guard let suspension, let build = suspension.interceptor.match(event) else { return false }
        // Keep only the fact of acceptance after teardown releases the matcher.
        // Duplicates are consumed without notifying observers again.
        if suspension.answers.reserve(.success(build)) {
            accepted = true
            acceptance.publish()
        }
        return true
    }

    var closed: Bool { phase.outcome != nil }
    var containsCaller: Bool {
        guard let caller = ExecutionOwner.current else { return false }
        return caller.belongs(to: id) || children.contains { $0.node.containsCaller }
    }

    // A replacement cannot start until every earlier teardown has returned.
    // This also covers cleanup running on a descendant of an earlier owner.
    var predecessorContainsCaller: Bool {
        guard predecessor != nil, ExecutionOwner.current != nil else { return false }
        var prior = predecessor
        while let node = prior {
            if node.containsCaller { return true }
            prior = node.predecessor
        }
        return false
    }

    func active(_ type: ObjectIdentifier) -> Child? {
        _ = membership.value
        guard !closed, let child = currentChildren[type], !child.node.closed else { return nil }
        return child
    }

    func waitForChild(_ type: ObjectIdentifier, until deadline: Waiters.Deadline?) async throws {
        // A stopping child is hidden from lookup but still joins its
        // predecessors. Check the same dependencies as for a live child.
        if predecessorContainsCaller { throw DependencyCycle() }
        if let prior = currentChildren[type]?.node, prior.closed { try prior.checkWait() }
        try await waiters.wait(type, until: deadline)
    }

    func install(_ child: CycleNode, handle: any Sendable) {
        guard !closed else {
            child.cleanup = nil
            child.phase = .ended(.cancelled(.parentStopped))
            child.finishStreams()
            return
        }
        let entry = Child(node: child, handle: handle)
        children.append(entry)
        var pending: [CycleNode] = []
        let type = child.definitionType
        failures[type] = nil
        let previous = currentChildren.updateValue(entry, forKey: type)?.node
        if let previous {
            child.timing.info.log(.replacing(previous.id))
            previous.detach(.cancelled(.replaced), pending: &pending)
        }
        // Establish the join chain before a synchronous observer can reenter.
        child.predecessor = previous ?? predecessor
        pending.forEach { $0.notifyStop() }
        membership.publish()
    }

    private func remove(_ child: CycleNode) {
        children.removeAll { $0.node === child }
        if currentChildren[child.definitionType]?.node === child { currentChildren[child.definitionType] = nil }
    }

    /// All cycle work waits behind the same replacement. Requests can leave
    /// that queue on cancellation without waiting for the old cycle to stop.
    @discardableResult
    func launch(
        priority: TaskPriority? = nil,
        _ body: @escaping @MainActor @Sendable () async -> Void
    ) -> Task<Void, Never>? {
        guard !closed else { return nil }
        let id = UUID()
        let task = Task(priority: priority) {
            defer { jobs[id] = nil }
            await joinPredecessor()
            guard !closed, !Task.isCancelled else { return }
            await body()
        }
        jobs[id] = task
        return task
    }

    private func joinPredecessor() async {
        guard let predecessor else { return }
        await predecessor.teardown?.value
        self.predecessor = nil
        admission.wake()
    }

    func waitForAdmission() async throws {
        if predecessorContainsCaller { throw DependencyCycle() }
        if predecessor != nil { try await admission.wait() }
    }

    /// Withdraw synchronously on stop, but keep the job that joins cleanup
    /// uncancelled so its caller receives the first accepted result.
    func launchRequest<T: Sendable>(
        withdraw: @escaping (any Error) -> Void,
        run: @escaping @MainActor () async -> T
    ) -> Task<T, Never> {
        let id = UUID()
        let task = Task {
            defer { pendingRequests[id] = nil }
            return await run()
        }
        pendingRequests[id] = (withdraw, { _ = await task.value })
        return task
    }

    func transition(_ next: Phase) {
        guard !closed else { return }
        phase = next
        // Timing hooks can synchronously replace this execution. Publish the
        // committed state first so the stream cannot lose it or repeat stopping.
        publishState?(next)
        if case .ready = next {
            waiters.wake()
            parent?.waiters.wake(definitionType)
            endExecution(nil)
            guard !closed else { return }
        }
        status.publish()
        if case .ready = next { drainInbox() }
    }

    private func endExecution(_ error: (any Error)?) {
        let span = executionSpan
        executionSpan = nil
        span?.finish(.init(error))
    }

    func close(_ outcome: Outcome) {
        var pending: [CycleNode] = []
        detach(outcome, pending: &pending)
        pending.forEach { $0.notifyStop() }
    }

    private func detach(_ outcome: Outcome, pending: inout [CycleNode]) {
        guard !closed else { return }
        if case .cancelled(let reason) = outcome { timing.info.log(.stopping(reason)) }
        phase = .stopping(outcome)
        // Descendant subscriptions created by a parent observer will replay
        // this phase. Publish to existing streams before notifying observers.
        publishState?(phase)
        teardown = Task {
            if resident { endExecution(outcome.error) }
            let span = timing.begin(.teardown)
            let warning = Task.detached(priority: .utility) {
                try await Task.sleep(for: .seconds(5))
                logger.warning("Teardown still waiting after 5s")
            }
            defer { warning.cancel() }
            for job in jobs.values { await job.value }
            for request in pendingRequests.values { await request.join() }
            await joinPredecessor()
            for child in children { await child.node.teardown?.value }
            if let cleanup { await ExecutionOwner(id).run { await cleanup(outcome) } }
            cleanup = nil
            span?.finish(.succeeded)
            if !resident { endExecution(outcome.error) }
            phase = .ended(outcome)
            parent?.remove(self)
            waiters.wake()
            finishStreams()
            teardown = nil
            status.publish()
        }
        pending.append(self)
        for request in pendingRequests.values {
            request.withdraw(outcome.error ?? CancellationReason.parentStopped)
        }
        for child in children {
            child.node.detach(.cancelled(.parentStopped), pending: &pending)
        }
    }

    private func finishStreams() {
        publishState?(phase)
        publishState = nil
        progress.finish()
    }

    private func notifyStop() {
        waiters.wakeOnStop(resident: resident)
        if resident, case .stopping(let outcome) = phase, let parent,
            !parent.closed, parent.currentChildren[definitionType]?.node === self
        {
            if case .failed(let failure) = outcome {
                parent.failures[definitionType] = failure.error
            }
            parent.waiters.wake(definitionType, error: outcome.error)
        }

        suspension?.answers.withdraw()
        suspension = nil
        events.removeAll()
        requests.removeAll()
        drainInbox()
        for job in jobs.values { job.cancel() }
        status.publish()
        parent?.membership.publish()
    }
}
