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

struct BootRunID: Equatable, Sendable {
    let ownerID: UUID
    let attempt: UInt64
}

/// Owns one replaceable execution of an immutable application boot plan.
///
/// Call ``start()`` to begin booting and ``waitUntilReady()`` wherever work must
/// suspend until the current execution succeeds. Starting again cancels and
/// supersedes the previous execution. Existing readiness waiters follow the
/// replacement execution. Releasing the coordinator requests cancellation of
/// all work owned by the run. The coordinator supports Observation, and
/// ``stateUpdates`` provides the same lifecycle as an asynchronous stream.
public final class Bootstrap: Observable, Sendable {
    /// The original error and diagnostic type of a failed boot.
    public typealias Failure = Hajime.Failure

    /// The lifecycle of a coordinator. Equality includes the boot attempt and
    /// ignores error payloads.
    public enum State: Equatable, Sendable {
        /// No execution has started.
        case idle
        /// A start request is waiting for teardown or executing its plan.
        case booting(attempt: UInt64)
        /// Required initialization succeeded. Background work may still be running.
        case ready
        /// The plan ended with an unhandled failure.
        case failed(Failure)
        /// Readiness was cancelled. Teardown can still be in progress.
        case cancelled

        /// Compares phases and boot attempt numbers, ignoring error payloads.
        public static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case let (.booting(a), .booting(b)): a == b
            case (.idle, .idle), (.ready, .ready),
                 (.failed, .failed), (.cancelled, .cancelled): true
            default: false
            }
        }

        fileprivate var result: Result<Void, any Error>? {
            switch self {
            case .idle, .booting: nil
            case .ready: .success(())
            case .failed(let failure): .failure(failure.error)
            case .cancelled: .failure(CancellationError())
            }
        }
    }

    /// A bootstrap cannot wait for its own initialization.
    public struct ReadinessCycle: Error, Sendable {}

    private typealias Waiter = CheckedContinuation<Void, any Error>

    private struct Run: Sendable {
        let id: BootRunID
        let tasks: BootTasks
        let task: Task<Void, Never>
    }

    private struct Storage {
        var state: State = .idle
        var run: Run?
        var waiters: [UUID: Waiter] = [:]
        var subscribers: [UUID: AsyncStream<State>.Continuation] = [:]

        mutating func transition(to next: State) -> [Waiter] {
            state = next
            for subscriber in subscribers.values { subscriber.yield(next) }
            guard next.result != nil else { return [] }
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
    }

    private let plan: PlanNode
    private let stepNames: [String]
    private let name: String
    private let instrumentation: BootInstrumentation
    private let ownerID = UUID()
    private let lock = OSAllocatedUnfairLock(initialState: Storage())
    private let feed = BootProgressFeed()
    private let registrar = ObservationRegistrar()

    /// A fresh, already-ready coordinator for previews or tests.
    ///
    /// Each access creates an independent empty plan with no start request.
    public static var ready: Bootstrap {
        let boot = Bootstrap(instrumentation: .disabled) {}
        boot.lock.withLock { $0.state = .ready }
        return boot
    }

    /// Creates a coordinator from inline declarations, evaluating the builder once.
    ///
    /// - Parameters:
    ///   - name: A stable public diagnostic name without sensitive values.
    ///   - instrumentation: The timing configuration for every run.
    ///   - content: The declarations to execute on each start.
    public init(
        _ name: String = "application",
        instrumentation: BootInstrumentation = .automatic,
        @PlanBuilder<Bootstrap> _ content: () -> PlanBuilder<Bootstrap>
    ) {
        var names: [String] = []
        plan = PlanNode.sequence(content().nodes).preparedForBootstrap(names: &names)
        stepNames = names
        self.name = name
        self.instrumentation = instrumentation
    }

    deinit {
        _ = requestCancellation(notify: false)
        let subscribers = lock.withLock { $0.subscribers.values }
        for subscriber in subscribers { subscriber.finish() }
    }

    /// The current observable lifecycle snapshot, readable from any isolation domain.
    public var state: State {
        registrar.access(self, keyPath: \.state)
        return lock.withLock { $0.state }
    }

    /// Whether required initialization succeeded for the current attempt.
    public var isReady: Bool { state == .ready }

    /// The number of step occurrences declared in the bootstrap plan.
    ///
    /// The count stays fixed across attempts. It includes repeated declarations,
    /// steps skipped by conditions and work inside ``Background``. An attempt
    /// can end before every step appears in ``progress``.
    public var stepCount: Int { stepNames.count }

    /// A current snapshot followed by every lifecycle transition in order.
    ///
    /// Each access creates an independent unbounded stream. Cancelling its
    /// consumer leaves the run alone. Releasing this coordinator ends the stream.
    public var stateUpdates: AsyncStream<State> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: State.self)
        continuation.onTermination = { [weak self] _ in
            _ = self?.lock.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        lock.withLock {
            $0.subscribers[id] = continuation
            continuation.yield($0.state)
        }
        return stream
    }

    /// The latest phase of each reached step in the current attempt, in order
    /// of first publication, followed by every subsequent change.
    ///
    /// Each access creates an independent unbounded stream. Subscribers already
    /// following a replaced attempt see its final events before the next plan
    /// begins. The stream ends after coordinator release and cooperative teardown.
    public var progress: AsyncStream<BootProgress> { feed.subscribe() }

    /// Failures reported after steps released readiness, in publication order.
    ///
    /// This snapshot resets on start. For live events, filter ``progress``
    /// with ``BootProgress/isNonFatalFailure``.
    public var nonFatalFailures: [StepFailure] { feed.failures }

    var hasBackgroundWork: Bool { lock.withLock { $0.run?.tasks.hasBackgroundWork == true } }
    var pendingReadinessCount: Int { lock.withLock { $0.waiters.count } }
    var stateUpdateSubscriberCount: Int { lock.withLock { $0.subscribers.count } }
    var progressSubscriberCount: Int { feed.subscriberCount }

    /// A reusable step for plans that depend on this application's initialization.
    ///
    /// This step calls ``waitUntilReady()`` when reached. An independent
    /// owner must call ``start()`` to initiate boot.
    public var readiness: Step {
        Step("readiness") { try await self.waitUntilReady() }
    }

    /// Schedules a new attempt and requests cancellation of its predecessor.
    ///
    /// Existing waiters follow the replacement. Its plan waits for all prior
    /// steps, including background work, to return before the new plan begins.
    public func start() {
        let requestedAt = ContinuousClock.now
        let (prior, previous) = lock.withLock { storage in
            let prior = storage.run
            let attempt = (prior?.id.attempt ?? 0) &+ 1
            let id = BootRunID(ownerID: ownerID, attempt: attempt)
            let previous = (storage.state, feed.reset(attempt: attempt))
            _ = storage.transition(to: .booting(attempt: attempt))
            let tasks = BootTasks(name: name, attempt: attempt)
            let task = ExecutionOwner(boot: id).task { [weak self, name, instrumentation, plan, stepNames, feed] in
                defer { tasks.finish() }
                let timing = BootRunInstrumentation(
                    bootstrap: name, attempt: attempt, configuration: instrumentation,
                    requestedAt: requestedAt, stepNames: stepNames
                )
                let context = BootExecutionContext(
                    instrumentation: timing, attempt: attempt, progress: feed, tasks: tasks
                )
                await prior?.task.value
                await withTaskCancellationHandler {
                    let result: Result<Void, any Error>
                    do {
                        try Task.checkCancellation()
                        timing.executionStarted()
                        try await Self.execute(plan, context: context, stepCount: stepNames.count)
                        try Task.checkCancellation()
                        result = .success(())
                    } catch {
                        tasks.cancel()
                        result = .failure(error)
                    }
                    timing.finish(result)
                    self?.finish(id, result: result)
                    await tasks.drain()
                } onCancel: {
                    tasks.cancel()
                }
            }
            storage.run = Run(id: id, tasks: tasks, task: task)
            return (prior, previous)
        }
        // An app error's deinit may synchronously read or change the coordinator.
        defer { withExtendedLifetime(previous) {} }
        prior?.task.cancel()
        notifyStateChanged()
    }

    /// Suspends until required initialization succeeds.
    ///
    /// Calls before the first start wait for that start. Cancelling an individual
    /// waiter leaves the run and other waiters alone. A background group
    /// can wait for readiness once it has released its budget. An app
    /// task created inside a required step shares its self-wait guard
    /// until the operation returns.
    ///
    /// - Throws: The original failure, `CancellationError` on cancellation,
    ///   or ``ReadinessCycle`` if initialization tries to wait for itself.
    public func waitUntilReady() async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: Waiter) in
                let result = lock.withLock { storage -> Result<Void, any Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if let result = storage.state.result { return result }
                    if let owner = ExecutionOwner.current, owner.bootID?.ownerID == ownerID,
                       owner.group?.isReleased != true {
                        return .failure(ReadinessCycle())
                    }
                    storage.waiters[id] = waiter
                    return nil
                }
                if let result { waiter.resume(with: result) }
            }
        } onCancel: {
            let waiter = lock.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }

    /// Revokes readiness and awaits all work owned by the current attempt.
    ///
    /// Cancellation is cooperative. A failed bootstrap keeps its original error.
    /// When called by one of its own steps, this only requests cancellation
    /// because the step cannot wait for itself to return. A superseded
    /// step cannot cancel its replacement. An app task created by a step
    /// shares its self-wait guard until the step's operation returns.
    /// After five seconds of pending teardown, Hajime logs one warning
    /// and keeps waiting for the attempt to finish.
    public func cancel() async {
        let current = ExecutionOwner.current?.bootID
        let caller = current?.ownerID == ownerID ? current : nil
        let task = requestCancellation(caller: caller)
        if caller == nil { await task?.value }
    }

    private func finish(_ id: BootRunID, result: Result<Void, any Error>) {
        let waiters: [Waiter]? = lock.withLock { storage in
            guard storage.run?.id == id, case .booting = storage.state else { return nil }
            let state: State = switch result {
            case .success: .ready
            case .failure(let error) where error is CancellationError: .cancelled
            case .failure(let error): .failed(Failure(error))
            }
            return storage.transition(to: state)
        }
        guard let waiters else { return }
        notifyStateChanged()
        waiters.forEach { $0.resume(with: result) }
    }

    private func requestCancellation(caller: BootRunID? = nil, notify: Bool = true) -> Task<Void, Never>? {
        let (run, waiters): (Run?, [Waiter]?) = lock.withLock { storage in
            // A step winding down must not cancel the attempt replacing it.
            if let caller, storage.run?.id != caller { return (nil, nil) }
            switch storage.state {
            case .cancelled, .failed: return (storage.run, nil)
            default: return (storage.run, storage.transition(to: .cancelled))
            }
        }
        if let waiters {
            run?.task.cancel()
            if notify { notifyStateChanged() }
            waiters.forEach { $0.resume(throwing: CancellationError()) }
        }
        return run?.task
    }

    private func notifyStateChanged() {
        registrar.withMutation(of: self, keyPath: \.state) {}
    }

    private static func execute(
        _ plan: PlanNode,
        context: BootExecutionContext,
        stepCount: Int
    ) async throws {
        try await HajimeLogTrace.withNewID(context.instrumentation.traceID) {
            hajimeLog.hajimeDebug(.bootStarted(stepCount: stepCount))

            do {
                try Task.checkCancellation()
                try await plan.execute(context: context)
                hajimeLog.hajimeDebug(.bootSucceeded)
            } catch is CancellationError {
                hajimeLog.hajimeDebug(.bootCancelled)
                throw CancellationError()
            } catch {
                hajimeLog.hajimeDebug(.bootFailed(error: error))
                throw error
            }
        }
    }
}
