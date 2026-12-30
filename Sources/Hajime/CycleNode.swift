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

/// A key is always local to the immediate parent. Capture it once during registration.
struct Key: Hashable {
    let type: ObjectIdentifier
    let id: AnyHashable
    init<C: Swappable>(_ type: C.Type, _ id: C.ID) {
        self.type = ObjectIdentifier(type)
        self.id = AnyHashable(id)
    }
}

extension Swappable {
    var key: Key { Key(Self.self, id) }
}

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
    var failures: [Key: any Error] = [:]
    var publishState: ((Phase) -> Void)?
    nonisolated let timing: Timing
    nonisolated var id: UUID { timing.info.id }
    var executionSpan: Span?
    let key: Key?
    let resident: Bool
    weak var parent: CycleNode?
    private(set) var children: [Child] = []
    private let membership = Revision()
    private let status = Revision()
    private var cleanup: (@Sendable (Outcome) async -> Void)?
    private(set) var phase: Phase
    private(set) var teardown: Task<Void, Never>?
    struct Job {
        let task: Task<Void, Never>
        let withdraw: (@Sendable (any Error) -> Void)?
    }
    var jobs: [UUID: Job] = [:]
    var suspension: Suspension?
    private lazy var acceptance = Revision()
    private var accepted = false
    var output: (any Sendable)?
    var keyedRequests: [AnyHashable: (slot: UUID, job: UUID)] = [:]
    var predecessor: Task<Void, Never>?

    init<C: Cycle>(
        _ definition: C, resident: Bool, parent: CycleNode? = nil, instrumentation: Instrumentation? = nil
    ) {
        timing = Timing(
            info: ExecutionInfo(definition, parentID: parent?.id),
            configuration: instrumentation ?? parent?.timing.configuration ?? .automatic
        )
        self.parent = parent
        self.resident = resident
        key = (definition as? any Swappable)?.key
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

    func active(_ key: Key) -> Child? {
        _ = membership.value
        guard !closed else { return nil }
        return children.last { $0.node.key == key && !$0.node.closed }
    }

    func install(_ child: CycleNode, handle: any Sendable) {
        guard !closed else {
            child.cleanup = nil
            child.phase = .ended(.cancelled(.parentStopped))
            child.finishStreams()
            return
        }
        let old = child.key.flatMap { key in children.last { $0.node.key == key }?.node }
        if let key = child.key { failures[key] = nil }
        children.append(Child(node: child, handle: handle))
        var pending: [CycleNode] = []
        if let old { child.timing.info.log(.replacing(old.id)) }
        old?.detach(.cancelled(.replaced), pending: &pending)
        child.predecessor = old?.teardown ?? predecessor
        // Publish only after the join chain is complete.
        pending.forEach { $0.notifyStop() }
        membership.publish()
    }

    func transition(_ next: Phase) {
        guard !closed else { return }
        phase = next
        // Timing hooks can synchronously replace this execution. Publish the
        // committed state first so the stream cannot lose it or repeat stopping.
        publishState?(next)
        if case .ready = next {
            waiters.wake()
            if let key { parent?.waiters.wake(key) }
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
        let descendants = children
        // Revoke callbacks before observers can act on the replacement.
        for job in jobs.values { job.withdraw?(outcome.error ?? CancellationReason.parentStopped) }
        let tasks = jobs.values.map(\.task)
        teardown = Task {
            if resident { endExecution(outcome.error) }
            let span = timing.begin(.teardown)
            let warning = Task.detached(priority: .utility) {
                try await Task.sleep(for: .seconds(5))
                logger.warning("Teardown still waiting after 5s")
            }
            defer { warning.cancel() }
            for task in tasks { await task.value }
            await predecessor?.value
            for child in descendants { await child.node.teardown?.value }
            if let cleanup {
                self.cleanup = nil
                await ExecutionOwner(id).run { await cleanup(outcome) }
            }
            span?.finish(.succeeded)
            if !resident { endExecution(outcome.error) }
            phase = .ended(outcome)
            parent?.children.removeAll { $0.node === self }
            waiters.wake()
            finishStreams()
            teardown = nil
            status.publish()
        }
        pending.append(self)
        for child in descendants {
            child.node.detach(.cancelled(.parentStopped), pending: &pending)
        }
    }

    private func finishStreams() {
        publishState?(phase)
        publishState = nil
        progress.finish()
    }

    private func notifyStop() {
        waiters.wakeChildren()
        if case .stopping(let outcome) = phase, let key, let parent,
            !parent.closed, parent.active(key) == nil
        {
            if case .failed(let failure) = outcome, resident {
                parent.failures[key] = failure.error
            }
            parent.waiters.wake(key, error: outcome.error)
        }
        if resident { waiters.wake(all: true) }

        suspension?.answers.withdraw()
        suspension = nil
        events.removeAll()
        requests.removeAll()
        drainInbox()
        // Request jobs receive the reason through withdrawal. They must stay
        // alive to deliver the winning result and join provider cleanup.
        for job in jobs.values where job.withdraw == nil { job.task.cancel() }
        status.publish()
        parent?.membership.publish()
    }
}
