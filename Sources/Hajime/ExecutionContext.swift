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

/// A standalone plan only needs timing. Cycle startup also supplies a progress
/// feed and a lifetime for work released from its required sequence.
struct ExecutionContext: Sendable {
    struct Boot: Sendable {
        let id: UUID
        let progress: BootProgressFeed
        let tasks: BootTasks

        func start(
            _ content: PlanBuilder<Hajime.Startup>?, name: String, instrumentation: Instrumentation,
            after predecessor: Task<Void, Never>?,
            settled: @escaping @MainActor @Sendable (Outcome) -> Void
        ) -> Task<Void, Never> {
            var names: [String] = []
            let plan = PlanNode.sequence(content?.nodes ?? []).preparedForStartup(names: &names)
            progress.stepCount = names.count
            let requestedAt = ContinuousClock.now
            return ExecutionOwner(.boot(id)).task { [names] in
                defer { tasks.finish() }
                let timing = RunInstrumentation(
                    name: name, configuration: instrumentation,
                    requestedAt: requestedAt, stepNames: names
                )
                await predecessor?.value
                await withTaskCancellationHandler {
                    let outcome = await ExecutionContext(instrumentation: timing, boot: self).run(plan)
                    await settled(outcome)
                    await tasks.drain()
                } onCancel: {
                    tasks.cancel()
                }
            }
        }
    }

    typealias Outcome = Result<Void, any Error>
    private let instrumentation: RunInstrumentation
    private let boot: Boot?
    var group: BackgroundGroup?

    init(instrumentation: RunInstrumentation, boot: Boot? = nil) {
        self.instrumentation = instrumentation
        self.boot = boot
    }

    // Decide the outcome once, after all required children have returned.
    // Timing and callers must agree even if cancellation arrived during cleanup.
    func run(_ plan: PlanNode) async -> Outcome {
        let result: Outcome = await HajimeLogTrace.withNewID(instrumentation.traceID) {
            do {
                try Task.checkCancellation()
                if let boot {
                    instrumentation.executionStarted()
                    hajimeLog.hajimeDebug(.bootStarted(stepCount: boot.progress.stepCount))
                }
                try await execute(plan)
                try Task.checkCancellation()
                if boot != nil { hajimeLog.hajimeDebug(.bootSucceeded) }
                return .success(())
            } catch {
                let failure: any Error
                if Task.isCancelled {
                    failure = boot == nil ? CancellationReason.reader : CancellationReason.explicit
                } else {
                    failure = error.operationError
                }
                if let boot {
                    boot.tasks.cancel()
                    hajimeLog.hajimeDebug(Hajime.isCancellation(failure) ? .bootCancelled : .bootFailed(error: failure))
                }
                return .failure(failure)
            }
        }
        instrumentation.finish(result)
        return result
    }

    private func execute(_ node: PlanNode) async throws {
        try Task.checkCancellation()
        switch node {
        case .step(let step):
            try await execute(step)
        case .sequence(let nodes, let conditions):
            guard try await conditions.evaluate() else {
                node.forEachStep { report($0, .skipped) }
                return
            }
            for child in nodes { try await execute(child) }
        case .background(let child, let budget):
            try await executeBackground(child, budget: budget)
        case .parallel(let nodes):
            try await executeParallel(nodes)
        }
    }

    private func executeParallel(_ nodes: [PlanNode]) async throws {
        let span = instrumentation.start(.parallel)
        hajimeLog.hajimeDebug(.parallelStarted(childCount: nodes.count))
        do {
            if nodes.count == 1, let node = nodes.first {
                try await execute(node)
            } else {
                try await withThrowingDiscardingTaskGroup { group in
                    for node in nodes { group.addTask { try await execute(node) } }
                }
            }
            try Task.checkCancellation()
            hajimeLog.hajimeDebug(.parallelSucceeded(childCount: nodes.count))
            span?.finish(.succeeded)
        } catch {
            let outcome = Task.isCancelled ? CancellationError() : error
            if Hajime.isCancellation(outcome) {
                hajimeLog.hajimeDebug(.parallelCancelled(childCount: nodes.count))
            } else {
                hajimeLog.hajimeDebug(.parallelFailed(childCount: nodes.count, error: outcome))
            }
            span?.finish(.init(outcome))
            throw outcome
        }
    }

    func execute(_ step: Step) async throws {
        boot?.tasks.enter(step)
        defer { boot?.tasks.leave(step) }
        guard try await step.shouldRun() else { return report(step, .skipped) }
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

    private func executeBackground(_ node: PlanNode, budget: Duration) async throws {
        guard let boot else {
            preconditionFailure("Only cycle startup can declare background work")
        }
        // Waiting on a task handle can elevate it to the waiter's priority.
        // Keep the group driver at the lowest requested step priority.
        var names: [String] = []
        var priority: TaskPriority?
        node.forEachStep { step in
            names.append(step.name)
            priority = min(priority ?? step.priority, step.priority)
        }
        let group = BackgroundGroup(progress: boot.progress, budget: budget)
        var child = self
        child.group = group
        let span = instrumentation.start(.background(steps: names))
        let wait = budget > .zero ? instrumentation.start(.readinessBudget(steps: names)) : nil
        let deadline = ContinuousClock.now.advanced(by: budget)
        let channel = budget > .zero ? AsyncStream.makeStream(of: Outcome.self) : nil
        let driver = boot.tasks.launch(priority: priority) { [child, sender = channel?.continuation] in
            let result: Outcome
            do {
                try await ExecutionOwner(.boot(boot.id), group: group).run {
                    try await child.execute(node)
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

        // Only the timer is disposable. The cycle retains the original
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

    private func perform(_ step: Step) async -> Outcome {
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
            if Hajime.isCancellation(outcome) {
                hajimeLog.hajimeDebug(.stepCancelled(name: step.name))
            } else {
                hajimeLog.hajimeDebug(.stepFailed(name: step.name, error: outcome))
            }
            span?.finish(.init(outcome))
            return .failure(outcome)
        }
    }

    private func complete(_ step: Step, _ result: Outcome, released: Bool) {
        switch result {
        case .success:
            report(step, .succeeded)
        case .failure(let error) where Hajime.isCancellation(error):
            report(step, .cancelled)
        case .failure(let error):
            let failure = Hajime.Failure(error)
            report(step, .failed(failure), nonFatal: released)
            if released {
                hajimeLog.hajimeWarning(.nonFatalFailure(
                    step: step.name, attempt: 1, errorType: failure.errorType
                ))
            }
        }
    }

    private func report(_ step: Step, _ phase: BootProgress.Phase, nonFatal: Bool = false) {
        guard let boot else { return }
        boot.progress.publish(.init(
            id: step.progressID, attempt: 1, name: step.name, phase: phase,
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
    private let progress: BootProgressFeed
    private let budget: Duration

    init(progress: BootProgressFeed, budget: Duration) {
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
        progress.publish(.init(id: id, attempt: 1, name: name, phase: .continuing))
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

    init(name: String) {
        self.name = name
    }

    func enter(_ step: Step) {
        lock.withLock { $0.active[step.progressID] = step.name }
    }

    func leave(_ step: Step) {
        lock.withLock { $0.active[step.progressID] = nil }
    }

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
        return .slowTeardown(boot: name, attempt: 1, elapsed: elapsed, steps: active.values.sorted())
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
