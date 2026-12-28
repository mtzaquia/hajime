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
final class Bootstrap: Observable, Sendable {
    /// The lifecycle of a coordinator. Equality includes the boot attempt and
    /// ignores error payloads.
    enum State: Equatable, Sendable {
        /// No execution has started.
        case idle
        /// A start request is waiting for teardown or executing its plan.
        case booting(attempt: UInt64)
        /// Required initialization succeeded. Background work may still be running.
        case ready
        /// The plan ended with an unhandled failure.
        case failed(Hajime.Failure)
        /// Readiness was cancelled. Teardown can still be in progress.
        case cancelled

        /// Compares phases and boot attempt numbers, ignoring error payloads.
        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case let (.booting(a), .booting(b)): a == b
            case (.idle, .idle), (.ready, .ready),
                 (.failed, .failed), (.cancelled, .cancelled): true
            default: false
            }
        }
    }

    private typealias Outcome = Result<Void, any Error>
    private typealias Waiter = CheckedContinuation<Void, any Error>

    private struct Run: Sendable {
        let id: BootRunID
        let stepCount: Int
        let tasks: BootTasks
        let task: Task<Void, Never>
    }

    private struct Storage {
        private(set) var state: State = .idle {
            didSet {
                for subscriber in subscribers.values { subscriber.yield(state) }
            }
        }
        // State collapses cancellation reasons. Keep the exact result for late waiters.
        private(set) var result: Outcome?
        var run: Run?
        var waiters: [UUID: Waiter] = [:]
        var subscribers: [UUID: AsyncStream<State>.Continuation] = [:]

        mutating func begin(attempt: UInt64) {
            result = nil
            state = .booting(attempt: attempt)
        }

        mutating func settle(_ outcome: Outcome) -> [Waiter] {
            result = outcome
            state = switch outcome {
            case .success: .ready
            case .failure(is CancellationReason): .cancelled
            case .failure(let error): .failed(Hajime.Failure(error))
            }
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
    }

    private struct Startup: Sendable {
        let plan: PlanNode
        let stepNames: [String]

        init(_ content: PlanBuilder<Hajime.Startup>) {
            var names: [String] = []
            plan = PlanNode.sequence(content.nodes).preparedForBootstrap(names: &names)
            stepNames = names
        }
    }

    private let reusable: Startup
    private let instrumentation: Instrumentation
    let ownerID = UUID()
    private let lock = OSAllocatedUnfairLock(initialState: Storage())
    private let feed = BootProgressFeed()
    private let registrar = ObservationRegistrar()

    /// The diagnostic name shared by every attempt. Defaults to `"application"`.
    let name: String

    /// A fresh, already-ready coordinator for previews or tests.
    ///
    /// Each access creates an independent empty plan with no start request.
    static var ready: Bootstrap {
        let boot = Bootstrap(instrumentation: .disabled) {}
        boot.skipStartup()
        return boot
    }

    /// Creates a coordinator from inline declarations, evaluating the builder once.
    ///
    /// - Parameters:
    ///   - name: A stable public diagnostic name without sensitive values.
    ///   - instrumentation: The timing configuration for every run.
    ///   - content: The declarations to execute on each start.
    init(
        _ name: String = "application",
        instrumentation: Instrumentation = .automatic,
        @PlanBuilder<Hajime.Startup> _ content: () -> PlanBuilder<Hajime.Startup>
    ) {
        reusable = Startup(content())
        self.name = name
        self.instrumentation = instrumentation
    }

    deinit {
        _ = requestCancellation(notify: false)
        let subscribers = lock.withLock { $0.subscribers.values }
        for subscriber in subscribers { subscriber.finish() }
    }

    /// The current observable lifecycle snapshot, readable from any isolation domain.
    var state: State {
        registrar.access(self, keyPath: \.state)
        return lock.withLock { $0.state }
    }

    /// Whether required initialization succeeded for the current attempt.
    var isReady: Bool { state == .ready }

    /// The number of step occurrences declared in the bootstrap plan.
    ///
    /// The count stays fixed across attempts. It includes repeated declarations,
    /// steps skipped by conditions and work inside ``Background``. An attempt
    /// can end before every step appears in ``progress``.
    var stepCount: Int { lock.withLock { $0.run?.stepCount ?? reusable.stepNames.count } }

    /// A current snapshot followed by every lifecycle transition in order.
    ///
    /// Each access creates an independent unbounded stream. Cancelling its
    /// consumer leaves the run alone. Releasing this coordinator ends the stream.
    var stateUpdates: AsyncStream<State> {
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
    var progress: AsyncStream<BootProgress> { feed.subscribe() }

    func finishProgress() { feed.finish() }

    /// Failures reported after steps released readiness, in publication order.
    ///
    /// This snapshot resets on start. For live events, filter ``progress``
    /// with ``BootProgress/isNonFatalFailure``.
    var nonFatalFailures: [Hajime.StepFailure] { feed.failures }

    var hasBackgroundWork: Bool { lock.withLock { $0.run?.tasks.hasBackgroundWork == true } }
    var pendingReadinessCount: Int { lock.withLock { $0.waiters.count } }
    var stateUpdateSubscriberCount: Int { lock.withLock { $0.subscribers.count } }
    var progressSubscriberCount: Int { feed.subscriberCount }

    /// A reusable step for plans that depend on this application's initialization.
    ///
    /// This step calls ``waitUntilReady()`` when reached. An independent
    /// owner must call ``start()`` to initiate boot.
    var readiness: Step {
        Step("readiness") { try await self.waitUntilReady() }
    }

    // Only used on a fresh coordinator, before it has any waiters.
    func skipStartup() {
        _ = lock.withLock { $0.settle(.success(())) }
    }

    /// Schedules a new attempt. Existing waiters follow the replacement.
    /// A cycle supplies its declarations once its handle exists. Only the task
    /// retains those steps, since they can capture that very handle.
    func start(
        _ content: PlanBuilder<Hajime.Startup>? = nil, after predecessor: Task<Void, Never>? = nil,
        settled: (@MainActor @Sendable (Result<Void, any Error>) -> Void)? = nil
    ) {
        let startup = content.map(Startup.init) ?? reusable
        let requestedAt = ContinuousClock.now
        let (prior, previous) = lock.withLock { storage in
            let prior = storage.run
            let attempt = (prior?.id.attempt ?? 0) &+ 1
            let id = BootRunID(ownerID: ownerID, attempt: attempt)
            let previous = (storage.state, feed.reset(attempt: attempt))
            storage.begin(attempt: attempt)
            let tasks = BootTasks(name: name, attempt: attempt)
            let task = ExecutionOwner(.boot(id)).task { [weak self, name, instrumentation, feed] in
                defer { tasks.finish() }
                let timing = RunInstrumentation(
                    name: name, attempt: attempt, configuration: instrumentation,
                    requestedAt: requestedAt, stepNames: startup.stepNames
                )
                let context = ExecutionContext(instrumentation: timing, boot: .init(
                    id: id, progress: feed, tasks: tasks, stepCount: startup.stepNames.count
                ))
                await predecessor?.value
                await prior?.task.value
                await withTaskCancellationHandler {
                    let result = await context.run(startup.plan)
                    if self?.finish(id, result: result) == true { await settled?(result) }
                    await tasks.drain()
                } onCancel: {
                    tasks.cancel()
                }
            }
            storage.run = Run(id: id, stepCount: startup.stepNames.count, tasks: tasks, task: task)
            return (prior, previous)
        }
        // An app error's deinit may synchronously read or change the coordinator.
        defer { withExtendedLifetime(previous) {} }
        prior?.task.cancel()
        notifyStateChanged()
    }

    var wouldWaitForSelf: Bool {
        guard let owner = ExecutionOwner.current, case .boot(let run) = owner.id else { return false }
        return run.ownerID == ownerID && owner.group?.isReleased != true
    }

    /// Suspends until required initialization succeeds.
    ///
    /// Calls before the first start wait for that start. Cancelling an individual
    /// waiter leaves the run and other waiters alone. A background group
    /// can wait for readiness once it has released its budget. An app
    /// task created inside a required step shares its self-wait guard
    /// until the operation returns.
    ///
    /// - Throws: The original initialization failure, ``CancellationReason`` or
    ///   ``Hajime/DependencyCycle`` for a direct self-wait. A cancelled waiter
    ///   gets ``CancellationReason/reader``. Cancelling the bootstrap reports
    ///   ``CancellationReason/explicit`` to its waiters.
    func waitUntilReady() async throws {
        try await waitForSharedResult { id, waiter in
            lock.withLock { storage in
                if Task.isCancelled { return .failure(CancellationReason.reader) }
                if let result = storage.result { return result }
                if wouldWaitForSelf {
                    return .failure(Hajime.DependencyCycle())
                }
                storage.waiters[id] = waiter
                return nil
            }
        } remove: { id in
            lock.withLock { $0.waiters.removeValue(forKey: id) }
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
    func cancel() async {
        let caller: BootRunID?
        if case .boot(let run) = ExecutionOwner.current?.id, run.ownerID == ownerID {
            caller = run
        } else {
            caller = nil
        }
        let task = requestCancellation(caller: caller)
        if caller == nil { await task?.value }
    }

    private func finish(_ id: BootRunID, result: Outcome) -> Bool {
        let waiters: [Waiter]? = lock.withLock { storage in
            guard storage.run?.id == id, case .booting = storage.state else { return nil }
            return storage.settle(result)
        }
        // Live and later readiness readers must see the same cancellation.
        guard let waiters else { return false }
        notifyStateChanged()
        waiters.forEach { $0.resume(with: result) }
        return true
    }

    func requestCancellation(caller: BootRunID? = nil, notify: Bool = true) -> Task<Void, Never>? {
        let outcome: Outcome = .failure(CancellationReason.explicit)
        let (run, waiters): (Run?, [Waiter]?) = lock.withLock { storage in
            // A step winding down must not cancel the attempt replacing it.
            if let caller, storage.run?.id != caller { return (nil, nil) }
            switch storage.state {
            case .cancelled, .failed: return (storage.run, nil)
            default: return (storage.run, storage.settle(outcome))
            }
        }
        if let waiters {
            run?.task.cancel()
            if notify { notifyStateChanged() }
            waiters.forEach { $0.resume(with: outcome) }
        }
        return run?.task
    }

    private func notifyStateChanged() {
        registrar.withMutation(of: self, keyPath: \.state) {}
    }
}
