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

// A new owner replaces the caller's identity. Inline plans inherit it.
// Released groups still belong to their boot attempt for cancellation.
struct ExecutionOwner: Sendable {
    // A Task created by app code copies task locals. Its self-wait guard
    // expires when the originating closure returns, even if it entered a
    // nested plan in the meantime. Structured children finish within the scope.
    fileprivate final class Scope: Sendable {
        let owner: ExecutionOwner
        let parent: Scope?
        let active = OSAllocatedUnfairLock(initialState: true)

        init(_ owner: ExecutionOwner, parent: Scope?) {
            self.owner = owner
            self.parent = parent
        }

        var isActive: Bool {
            active.withLock { $0 } && (parent?.isActive ?? true)
        }
    }

    @TaskLocal private static var scope: Scope?

    static var current: ExecutionOwner? {
        guard let scope, scope.isActive else { return nil }
        return scope.owner
    }

    static func scoped<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        guard let owner = current else { return try await operation() }
        return try await owner.run(parent: scope, operation)
    }

    fileprivate func run<T: Sendable>(
        parent: Scope? = nil, _ operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        let scope = Scope(self, parent: parent)
        defer { scope.active.withLock { $0 = false } }
        return try await Self.$scope.withValue(scope) { try await operation() }
    }

    let bootID: BootRunID?
    let resumableID: UUID?
    // An app task spawned by a step can inherit this marker and outlive
    // the run. It must not keep the group's progress subscriptions alive.
    private(set) weak var group: BackgroundGroup?

    init(boot: BootRunID, group: BackgroundGroup? = nil) {
        bootID = boot
        resumableID = nil
        self.group = group
    }

    init(resumable: UUID) {
        bootID = nil
        resumableID = resumable
    }

    func task(_ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        Task { await run(work) }
    }
}

/// A standalone plan only needs timing. A bootstrap also supplies a progress
/// feed and a lifetime for work released from its required sequence.
struct BootExecutionContext: Sendable {
    private typealias StepResult = Result<Void, any Error>
    let instrumentation: BootRunInstrumentation
    let attempt: UInt64
    let progress: BootProgressFeed?
    let tasks: BootTasks?
    var group: BackgroundGroup?

    init(
        instrumentation: BootRunInstrumentation, attempt: UInt64 = 1,
        progress: BootProgressFeed? = nil, tasks: BootTasks? = nil
    ) {
        self.instrumentation = instrumentation
        self.attempt = attempt
        self.progress = progress
        self.tasks = tasks
    }

    func skip(_ step: Step) { report(step, .skipped) }

    func execute(_ step: Step) async throws {
        tasks?.enter(step)
        defer { tasks?.leave(step) }
        guard try await step.shouldRun() else { return skip(step) }
        try Task.checkCancellation()
        report(step, .running)
        group?.started(step)
        let task = Task(priority: step.priority) { await perform(step) }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        let released = group?.ended(step) ?? false
        complete(step, result, released: released)
        try Task.checkCancellation()
        try result.get()
    }

    func executeBackground(_ node: PlanNode, budget: Duration) async throws {
        guard let tasks, let progress, let id = ExecutionOwner.current?.bootID else {
            preconditionFailure("Only a bootstrap can declare background work")
        }
        // Waiting on a task handle can elevate it to the waiter's priority.
        // Keep the group driver at the lowest requested step priority.
        var names: [String] = []
        var priority: TaskPriority?
        node.forEachStep { step in
            names.append(step.name)
            priority = min(priority ?? step.priority, step.priority)
        }
        let group = BackgroundGroup(attempt: attempt, progress: progress, budget: budget)
        var child = self
        child.group = group
        let span = instrumentation.start(.background(steps: names))
        let wait = budget > .zero ? instrumentation.start(.readinessBudget(steps: names)) : nil
        let deadline = ContinuousClock.now.advanced(by: budget)
        let channel = budget > .zero ? AsyncStream.makeStream(of: StepResult.self) : nil
        let driver = tasks.launch(priority: priority) { [child, sender = channel?.continuation] in
            let result: StepResult
            do {
                try await ExecutionOwner(boot: id, group: group).run {
                    try await node.execute(context: child)
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            let released = group.finished()
            span?.finish(.init(result))
            if !released { sender?.yield(result) }
            sender?.finish()
        }
        guard let driver else {
            span?.finish(.cancelled)
            wait?.finish(.cancelled)
            throw CancellationError()
        }
        guard let channel else { return }

        // Only the timer is disposable. The bootstrap retains the original
        // task across expiry and joins it during teardown.
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            if group.release() { channel.continuation.finish() }
        }
        defer { timer.cancel() }
        let result = await withTaskCancellationHandler {
            var iterator = channel.stream.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            // A parallel sibling can cancel the wait before boot unwinds.
            driver.cancel()
        }
        if Task.isCancelled {
            wait?.finish(.cancelled)
            throw CancellationError()
        }
        if let result {
            wait?.finish(.init(result))
            try result.get()
        } else {
            wait?.finish(.releasedReadiness)
        }
    }

    private func perform(_ step: Step) async -> StepResult {
        let span = instrumentation.start(.step(name: step.name, priority: step.priority))
        hajimeLog.hajimeDebug(.stepStarted(name: step.name, priority: step.priority))
        let operation = instrumentation.start(.operation(step: step.name))
        do {
            try Task.checkCancellation()
            try await ExecutionOwner.scoped { try await step.operation() }
            try Task.checkCancellation()
            operation?.finish(.succeeded)
            hajimeLog.hajimeDebug(.stepSucceeded(name: step.name))
            span?.finish(.succeeded)
            return .success(())
        } catch {
            // The timer must see the failure before either completion hook runs.
            group?.recordFailure()
            let outcome = Task.isCancelled ? CancellationError() : error
            operation?.finish(.init(outcome))
            if outcome is CancellationError {
                hajimeLog.hajimeDebug(.stepCancelled(name: step.name))
            } else {
                hajimeLog.hajimeDebug(.stepFailed(name: step.name, error: outcome))
            }
            span?.finish(.init(outcome))
            return .failure(outcome)
        }
    }

    private func complete(_ step: Step, _ result: StepResult, released: Bool) {
        switch result {
        case .success:
            report(step, .succeeded)
        case .failure(is CancellationError):
            report(step, .cancelled)
        case .failure(let error):
            let failure = Bootstrap.Failure(error)
            report(step, .failed(failure), nonFatal: released)
            if released {
                hajimeLog.hajimeWarning(.nonFatalFailure(
                    step: step.name, attempt: attempt, errorType: failure.errorType
                ))
            }
        }
    }

    private func report(_ step: Step, _ phase: BootProgress.Phase, nonFatal: Bool = false) {
        progress?.publish(.init(
            id: step.progressID, attempt: attempt, name: step.name, phase: phase,
            isNonFatalFailure: nonFatal
        ))
    }
}

/// Serializes the deadline with step transitions. In particular, a failure
/// before the deadline stays fatal while its parallel siblings wind down.
final class BackgroundGroup: Sendable {
    private enum Phase {
        case waiting
        case released
        case closed
    }

    private struct Storage {
        var phase: Phase
        var active: [BootProgress.ID: String] = [:]
    }

    private let lock: OSAllocatedUnfairLock<Storage>
    private let attempt: UInt64
    private let progress: BootProgressFeed
    private let budget: Duration

    init(attempt: UInt64, progress: BootProgressFeed, budget: Duration) {
        self.attempt = attempt
        self.progress = progress
        self.budget = budget
        lock = OSAllocatedUnfairLock(initialState: Storage(phase: budget == .zero ? .released : .waiting))
    }

    var isReleased: Bool { lock.withLock { $0.phase == .released } }

    func started(_ step: Step) {
        lock.withLock {
            if $0.phase == .released { continuing(step.progressID, step.name) }
            else { $0.active[step.progressID] = step.name }
        }
    }

    func recordFailure() {
        lock.withLock {
            if $0.phase == .waiting { $0.phase = .closed }
        }
    }

    func ended(_ step: Step) -> Bool {
        lock.withLock {
            $0.active[step.progressID] = nil
            return $0.phase == .released
        }
    }

    func release() -> Bool {
        lock.withLock {
            guard $0.phase == .waiting else { return false }
            $0.phase = .released
            for (id, name) in $0.active { continuing(id, name) }
            $0.active.removeAll()
            return true
        }
    }

    func finished() -> Bool {
        lock.withLock {
            if $0.phase == .released { return true }
            $0.phase = .closed
            return false
        }
    }

    private func continuing(_ id: BootProgress.ID, _ name: String) {
        progress.publish(.init(id: id, attempt: attempt, name: name, phase: .continuing))
        hajimeLog.hajimeDebug(.stepReleasedReadiness(name: name, after: budget > .zero ? budget : nil))
    }
}

/// Tracks an attempt through teardown, independently of progress replay.
/// Only background drivers need explicit handles. The plan joins required work.
final class BootTasks: Sendable {
    private struct Storage {
        var tasks: [UUID: Task<Void, Never>] = [:]
        var active: [BootProgress.ID: String] = [:]
        var watchdog: Task<Void, Never>?
        var cancelled = false
        var drained: CheckedContinuation<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(initialState: Storage())
    private let name: String
    private let attempt: UInt64

    init(name: String, attempt: UInt64) {
        self.name = name
        self.attempt = attempt
    }

    func enter(_ step: Step) {
        lock.withLock { $0.active[step.progressID] = step.name }
    }

    func leave(_ step: Step) {
        lock.withLock { $0.active[step.progressID] = nil }
    }

    var hasBackgroundWork: Bool { lock.withLock { !$0.tasks.isEmpty } }

    func launch(
        priority: TaskPriority?, _ work: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never>? {
        let id = UUID()
        return lock.withLock { storage in
            guard !storage.cancelled else { return nil }
            let task = Task(priority: priority) { [self] in
                await work()
                finished(id)
            }
            storage.tasks[id] = task
            return task
        }
    }

    func cancel() {
        let tasks = lock.withLock { storage -> [Task<Void, Never>] in
            guard !storage.cancelled else { return [] }
            storage.cancelled = true
            let start = ContinuousClock.now
            // The warning must run independently of the cancelled task and
            // must never extend the lifetime of the attempt or app task locals.
            storage.watchdog = Task.detached(priority: .utility) { [weak self] in
                do { try await Task.sleep(until: start.advanced(by: .seconds(5)), clock: .continuous) }
                catch { return }
                if let warning = self?.pendingWarning(after: start.duration(to: .now)) {
                    hajimeLog.hajimeWarning(warning)
                }
            }
            return Array(storage.tasks.values)
        }
        for task in tasks { task.cancel() }
    }

    func pendingWarning(after elapsed: Duration) -> HajimeWarning? {
        let active = lock.withLock { $0.watchdog == nil ? nil : $0.active }
        guard let active else { return nil }
        return .slowTeardown(boot: name, attempt: attempt, elapsed: elapsed, steps: active.values.sorted())
    }

    func finish() {
        let watchdog = lock.withLock { storage in
            defer { storage.watchdog = nil }
            return storage.watchdog
        }
        watchdog?.cancel()
    }

    // Only the run waits here, after the last possible registration. Waiting
    // directly on each task would escalate utility work to the run's priority.
    func drain() async {
        await withCheckedContinuation { continuation in
            let empty = lock.withLock { storage in
                if storage.tasks.isEmpty { return true }
                storage.drained = continuation
                return false
            }
            if empty { continuation.resume() }
        }
    }

    private func finished(_ id: UUID) {
        let drained = lock.withLock { storage -> CheckedContinuation<Void, Never>? in
            storage.tasks.removeValue(forKey: id)
            guard storage.tasks.isEmpty else { return nil }
            defer { storage.drained = nil }
            return storage.drained
        }
        drained?.resume()
    }
}
