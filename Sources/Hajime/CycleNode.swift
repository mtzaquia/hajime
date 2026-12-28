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

// Only the reservation can happen off the main actor. Keep it atomic with
// startup and cancellation, and deliver observation outside the lock.
final class CycleStatus: Observable, Sendable {
    private let phase = OSAllocatedUnfairLock(initialState: Hajime.State.initializing)
    private let registrar = ObservationRegistrar()

    var state: Hajime.State {
        registrar.access(self, keyPath: \.state)
        return phase.withLock { $0 }
    }

    func reserve() -> Bool {
        phase.withLock {
            guard $0.acceptsCompletion else { return false }
            $0 = .finishing
            return true
        }
    }

    @MainActor private var reported = Hajime.State.initializing
    @MainActor private var observers: [UUID: AsyncStream<Hajime.State>.Continuation] = [:]

    // A callback can reserve .finishing before startup returns. Readiness
    // remains observable even when that phase does not change.
    @MainActor private var ready = false

    @MainActor var isReady: Bool {
        registrar.access(self, keyPath: \.isReady)
        return ready
    }

    @MainActor func revokeReadiness() {
        if ready { registrar.withMutation(of: self, keyPath: \.isReady) { ready = false } }
    }

    @MainActor func markReady() {
        registrar.withMutation(of: self, keyPath: \.isReady) {
            // A synchronous observer can replace this cycle before the write.
            ready = phase.withLock {
                if $0 == .initializing { $0 = .ready }
                return !$0.isTerminal
            }
        }
        report(state)
    }

    @MainActor func end(_ terminal: Hajime.State) {
        let previous = phase.withLock {
            let previous = $0
            $0 = terminal
            return previous
        }
        // A stop can overtake the main-actor task for a successful reservation.
        report(previous)
        report(terminal)
    }

    @MainActor func report(_ current: Hajime.State) {
        guard reported != current else { return }
        reported = current
        for observer in observers.values {
            observer.yield(current)
            if current.isTerminal { observer.finish() }
        }
        if current.isTerminal { observers.removeAll() }
        registrar.withMutation(of: self, keyPath: \.state) {}
    }

    @MainActor var updates: AsyncStream<Hajime.State> {
        report(state)
        let (stream, sink) = AsyncStream.makeStream(of: Hajime.State.self)
        sink.yield(reported)
        if reported.isTerminal { sink.finish() }
        else {
            let id = UUID()
            observers[id] = sink
            sink.onTermination = { [weak self] _ in
                Task { @MainActor in self?.observers[id] = nil }
            }
        }
        return stream
    }
}

// Tasks hold the node. Only the public handle owns its lifetime.
@MainActor
final class CycleNode {
    typealias Handle = Hajime.Cycle
    private struct Recipient { weak var node: CycleNode? }
    private typealias Route = ArraySlice<Recipient>
    private enum Decision { case pass(Plan?), handled(Plan?) }

    let name: String
    let progress = BootProgressFeed()
    private var startupTask: Task<Void, Never>?
    let status = CycleStatus()
    var publish: ((Error?) -> Void)?
    var onStop: (@isolated(any) @Sendable (Hajime.State) async -> Void)?
    private let id = UUID()
    private let instrumentation: Instrumentation
    private weak var parent: CycleNode?
    private var children: [Handle] = []
    private let readiness = Readiness<Void>()
    private let residents = Readiness<Handle>()
    private var residentFailures: [String: any Error] = [:]
    private var matchingKind: Handle.Type?
    private var isSharedResident: Bool { matchingKind == Handle.self }

    // Descendants can register before their parent starts. They share the
    // outstanding cleanup without ever waiting for their parent's readiness.
    private weak var retiring: CycleNode?
    private var predecessor: Task<Void, Never>? { retiring?.teardown }
    private var handlers: [ObjectIdentifier: (any Sendable) -> Decision] = [:]
    private var inbox: [(event: any Sendable, remaining: Route)] = []
    private var isDraining = false
    private struct Job {
        let task: Task<Void, Never>
        let submission: SharedResult<Void>?
    }
    private var work: [UUID: Job] = [:]
    private var current: [Plan.Identity: Hajime.Submission] = [:]
    private var teardown: Task<Void, Never>?
    private(set) var stopped = false

    init(_ name: String, instrumentation: Instrumentation, after retiring: CycleNode? = nil) {
        self.name = name
        self.instrumentation = instrumentation
        self.retiring = retiring
    }

    private func matching(_ name: String, kind: Handle.Type) -> Handle? {
        children.last { $0.node.matchingKind == kind && $0.name == name }
    }

    private func activeResident(_ name: String) -> Handle? {
        guard let child = matching(name, kind: Handle.self), !child.node.stopped else { return nil }
        return child
    }

    func spawn<Child: Handle>(
        _ name: String, policy: Hajime.Policy, instrumentation override: Instrumentation?,
        onStop: (@isolated(any) @Sendable (Hajime.State) async -> Void)?,
        make: (CycleNode) -> Child, activate: (Child) -> Void
    ) -> Child {
        let previous = stopped || policy == .independent ? nil : matching(name, kind: Child.self)
        if policy == .reuse, let existing = previous as? Child, !existing.node.stopped {
            return existing
        }
        let next = CycleNode(name, instrumentation: override ?? instrumentation, after: previous?.node ?? retiring)
        let child = make(next)
        guard !stopped else {
            next.close(CancellationReason.scopeEnded)
            return child
        }
        if policy != .independent { next.matchingKind = Child.self }
        next.parent = self
        next.onStop = onStop
        children.append(child)
        if next.isSharedResident { residentFailures[name] = nil }
        // A stop observer can synchronously reuse or replace the successor.
        // Register it before detaching, but drain old routes only after activation.
        var pending: [CycleNode] = []
        previous?.node.detach(CancellationReason.replaced, replacing: true, pending: &pending)
        if !next.stopped { activate(child) }
        for node in pending { node.drainInbox() }
        return child
    }

    func activate<End>(
        _ startup: PlanBuilder<Hajime.Startup>?, events: Hajime.Events<End>?, finish: ((End) -> Void)? = nil
    ) {
        guard !stopped else { return }
        handlers = events?.handlers.mapValues { handler in
            { [weak self] event in
                let response = handler(event)
                // During completion only matching duplicates are still consumed.
                if self?.status.state == .finishing {
                    if case .finish = response.action { return .handled(nil) }
                    return .pass(nil)
                }
                switch response.action {
                case .pass(let plan): return .pass(plan)
                case .handled(let plan): return .handled(plan)
                case .finish(let action):
                    finish?(action)
                    return .handled(nil)
                }
            }
        } ?? [:]
        if startup == nil && predecessor == nil {
            becameReady()
            return
        }
        let boot = ExecutionContext.Boot(id: id, progress: progress, tasks: BootTasks(name: name))
        startupTask = boot.start(startup, name: name, instrumentation: instrumentation, after: predecessor) { [weak self] result in
            // Draining queued events must not lend the startup task's
            // self-wait guard to tasks created by an application handler.
            ExecutionOwner.observing {
                switch result {
                case .success: self?.becameReady()
                case .failure(let error): self?.close(error)
                }
            }
        }
    }

    private func becameReady() {
        guard !stopped else { return }
        status.markReady()
        drainInbox()
        guard !stopped else { return }
        readiness.resolve(name, with: .success(()))
        if isSharedResident, let parent, let child = parent.activeResident(name), child.node === self {
            parent.residents.resolve(name, with: .success(child))
        }
    }

    var isReady: Bool { status.isReady }

    private var wouldWaitForSelf: Bool {
        guard let owner = ExecutionOwner.current else { return false }
        return owner.id == .boot(id) && owner.group?.isReleased != true
    }

    private func checkActive() throws {
        guard stopped else { return }
        switch status.state {
        case .failed(let failure): throw failure.error
        case .cancelled(let reason): throw reason
        default: throw CancellationReason.scopeEnded
        }
    }

    func waitUntilReady(timeout: Duration? = nil) async throws {
        if Task.isCancelled { throw CancellationReason.reader }
        try checkActive()
        if isReady { return }
        if wouldWaitForSelf { throw Hajime.DependencyCycle() }
        try await readiness.wait(for: name, timeout: timeout)
        try checkActive()
    }

    func waitUntilReady(_ resident: Hajime.Resident, timeout: Duration?) async throws -> Handle {
        if Task.isCancelled { throw CancellationReason.reader }
        guard !stopped else { throw CancellationReason.scopeEnded }
        if let child = activeResident(resident.name) {
            if child.isReady { return child }
            if child.node.wouldWaitForSelf { throw Hajime.DependencyCycle() }
        } else if let failure = residentFailures[resident.name] {
            throw failure
        }
        return try await residents.wait(for: resident.name, timeout: timeout) {
            self.activeResident(resident.name) == nil
        }
    }

    func send(_ event: any Sendable) {
        var route: [Recipient] = []
        collectHandlers(for: ObjectIdentifier(type(of: event)), into: &route)
        Self.deliver(event, to: route[...])
    }

    private func collectHandlers(for key: ObjectIdentifier, into route: inout [Recipient]) {
        guard !stopped else { return }
        for child in children.reversed() {
            child.node.collectHandlers(for: key, into: &route)
        }
        if handlers[key] != nil { route.append(Recipient(node: self)) }
    }

    private var mustQueue: Bool {
        publish == nil && (status.state == .initializing || !inbox.isEmpty)
    }

    private static func deliver(_ event: any Sendable, to route: Route) {
        var remaining = route
        while let recipient = remaining.popFirst() {
            guard let node = recipient.node else { continue }
            guard !node.stopped else { continue }
            if node.mustQueue {
                // Move only the remaining interceptors ahead of this readiness barrier.
                // Already visited nodes are never offered the event again.
                if remaining.contains(where: { $0.node?.publish != nil }) {
                    let interceptors = remaining.filter { $0.node?.publish != nil }
                    let residents = remaining.filter { $0.node?.publish == nil }
                    remaining = (interceptors + [Recipient(node: node)] + residents)[...]
                    continue
                }
                node.inbox.append((event, remaining))
                let depth = node.inbox.count
                if depth >= 64 && depth.nonzeroBitCount == 1 {
                    hajimeLog.hajimeWarning(.queuedEvents(count: depth))
                }
                return
            }
            if !node.passImmediately(event, remaining: remaining) { return }
        }
    }

    private func drainInbox() {
        guard !inbox.isEmpty else { return }
        isDraining = true
        defer {
            inbox.removeAll()
            isDraining = false
        }
        // A reentrant send joins the tail until the last handler has returned.
        // A handler can also replace this resident. Keep the cursor and skip
        // its handler for the tail, preserving the original routes in order.
        var index = 0
        while index < inbox.count {
            let (event, remaining) = inbox[index]
            index += 1
            if stopped || passImmediately(event, remaining: remaining) {
                Self.deliver(event, to: remaining)
            }
        }
    }

    private func passImmediately(_ event: any Sendable, remaining: Route) -> Bool {
        guard let decision = handlers[ObjectIdentifier(type(of: event))]?(event) else { return true }
        let plan: Plan
        let pass: Bool
        switch decision {
        case .pass(nil): return true
        case .handled(nil): return false
        case .pass(let work?): (plan, pass) = (work, true)
        case .handled(let work?): (plan, pass) = (work, false)
        }
        perform {
            do { try await plan.run(instrumentation: self.instrumentation) }
            catch {
                guard !self.stopped else { return }
                if !Hajime.isCancellation(error) {
                    hajimeLog.hajimeWarning(.eventFailure(errorType: hajimeErrorType(error)))
                }
            }
            if pass && !self.stopped { Self.deliver(event, to: remaining) }
        }
        return false
    }

    func submit(_ plan: Plan, policy: Hajime.Policy) -> Hajime.Submission {
        if stopped {
            let rejected = Hajime.Submission(plan.name)
            rejected.result.resolve(.failure(CancellationReason.scopeEnded))
            return rejected
        }

        let key = policy == .independent ? nil : plan.identity
        let previous = key.flatMap { current[$0] }
        if policy == .reuse, let previous { return previous }

        let submission = Hajime.Submission(plan.name)
        if let key { current[key] = submission }
        perform(submission: submission.result, replacing: previous?.result) {
            defer {
                if let key, self.current[key] === submission { self.current[key] = nil }
            }
            do {
                try await plan.run(instrumentation: self.instrumentation)
                submission.result.resolve(.success(()))
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error.operationError
                if !Hajime.isCancellation(failure) {
                    hajimeLog.hajimeWarning(.planFailure(name: plan.name, errorType: hajimeErrorType(failure)))
                }
                submission.result.resolve(.failure(failure))
            }
        }
        return submission
    }

    // Event plans, completions and submissions all join the same teardown.
    func perform(
        submission: SharedResult<Void>? = nil, replacing previous: SharedResult<Void>? = nil,
        _ action: @escaping @MainActor @Sendable () async -> Void
    ) {
        guard !stopped else { return }
        let key = submission?.id ?? UUID()
        let retired = previous.flatMap { work[$0.id]?.task }
        let task = Task {
            defer { work[key] = nil }
            // A cancelled intermediate replacement still joins the chain.
            await (retired ?? predecessor)?.value
            guard !Task.isCancelled else { return }
            await ExecutionOwner(.operation(key)).run { await action() }
        }
        work[key] = Job(task: task, submission: submission)
        previous?.resolve(.failure(CancellationReason.replaced))
        retired?.cancel()
    }

    var containsCaller: Bool {
        guard let owner = ExecutionOwner.current else { return false }
        return contains(owner.id)
    }

    private func contains(_ caller: ExecutionOwner.ID) -> Bool {
        switch caller {
        case .boot(let key) where key == id: return true
        case .operation(let key) where key == id || work[key] != nil: return true
        default: return children.contains { $0.node.contains(caller) }
        }
    }

    func stop() async {
        let member = containsCaller
        close(CancellationReason.explicit)
        if !member { await teardown?.value }
    }

    func close(_ reason: (any Error)?) {
        var pending: [CycleNode] = []
        detach(reason, pending: &pending)
        for node in pending { node.drainInbox() }
    }

    // Detach the entire subtree before resuming any queued delivery. No
    // closing sibling should be able to claim a route during teardown.
    private func detach(_ reason: (any Error)?, replacing: Bool = false, pending: inout [CycleNode]) {
        guard !stopped else { return }
        stopped = true
        let error = reason?.operationError
        let outcome: Hajime.State
        if let cause = error as? CancellationReason { outcome = .cancelled(cause) }
        else if let error { outcome = .failed(Hajime.Failure(error)) }
        else { outcome = .finished }
        let failure = error ?? CancellationReason.scopeEnded
        if isSharedResident, !replacing, let parent, !parent.stopped {
            if case .failed(let cause) = outcome { parent.residentFailures[name] = cause.error }
            parent.residents.resolve(name, with: .failure(failure))
        }
        // Publish the join task before any observer or cancellation handler
        // can start another attempt. Its body runs on the next main-actor turn.
        let descendants = children
        let jobs = work.values.map(\.task)
        let startup = startupTask
        scheduleTeardown(outcome, error: error, descendants: descendants, jobs: jobs, startup: startup)
        status.revokeReadiness()
        if error != nil { status.end(outcome) }
        readiness.resolve(name, with: .failure(failure))
        residents.close()
        residentFailures.removeAll()
        handlers.removeAll()
        if !inbox.isEmpty && !isDraining { pending.append(self) }
        for child in descendants { child.node.detach(CancellationReason.scopeEnded, pending: &pending) }
        current.removeAll()
        for job in work.values { job.submission?.resolve(.failure(CancellationReason.scopeEnded)) }
        for job in jobs { job.cancel() }
        startup?.cancel()
    }

    private func scheduleTeardown(
        _ outcome: Hajime.State, error: (any Error)?, descendants: [Handle],
        jobs: [Task<Void, Never>], startup: Task<Void, Never>?
    ) {
        let prior = predecessor
        teardown = ExecutionOwner.observing {
            Task {
                let warning = Task {
                    try await Task.sleep(for: .seconds(5))
                    hajimeLog.hajimeWarning(.slowCycleStop)
                }
                defer { warning.cancel() }
                for job in jobs { await job.value }
                await startup?.value
                await prior?.value
                for child in descendants { await child.node.teardown?.value }
                if let onStop {
                    self.onStop = nil
                    // A hook can call stop on its own cycle or an ancestor.
                    // Treat it as owned work so it never joins itself.
                    await ExecutionOwner(.operation(id)).run { await onStop(outcome) }
                }
                progress.finish()
                parent?.children.removeAll { $0.node === self }
                if error == nil { status.end(.finished) }
                publish?(error)
                publish = nil
                teardown = nil
            }
        }
    }
}
