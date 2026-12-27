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

/// A callback operation that accepts different application failure types.
public typealias Resumable<Input: Sendable> = Failable<any Error>.Resumable<Input>

extension Failable {
    /// A single-use operation that receives one external success or failure.
    ///
    /// The first read of ``value`` or a call to ``Scope/begin(_:policy:)``
    /// starts the optional initial plan once. A successful input
    /// becomes available to all readers after both plans succeed. A callback can
    /// arrive early, including synchronously inside the initial step.
    ///
    /// The first callback wins. If the initial plan fails, its error takes
    /// precedence over any buffered callback. All terminal outcomes are cached.
    ///
    /// A resumable with no initial plan accepts input immediately. Its continuation
    /// runs even when nobody is waiting. Use a fresh instance for each new request.
    public final class Resumable<Input: Sendable>: Observable, Sendable {
        /// The observable phase. Equality includes cancellation reasons and ignores failure payloads.
        public enum State: Equatable, Sendable {
            /// The initial plan has not started yet.
            case idle
            /// Waiting for prior teardown or executing the initial plan. Early input is buffered.
            case running
            /// The operation is waiting for its first callback.
            case awaitingResume
            /// The callback succeeded and the continuation is executing.
            case resuming
            /// The operation succeeded and its input is available.
            case completed
            /// A plan or the external callback failed.
            case failed(Hajime.Failure)
            /// The operation ended for this reason. Owned work can still be returning.
            case cancelled(CancellationReason)

            /// Whether the outcome is permanent, even if cancellation cleanup is still running.
            public var isTerminal: Bool {
                switch self {
                case .idle, .running, .awaitingResume, .resuming: false
                case .completed, .failed, .cancelled: true
                }
            }

            /// Compares phases and cancellation reasons, treating all failures as equal.
            public static func == (lhs: State, rhs: State) -> Bool {
                switch (lhs, rhs) {
                case (.idle, .idle), (.running, .running), (.awaitingResume, .awaitingResume),
                     (.resuming, .resuming), (.completed, .completed), (.failed, .failed): true
                case let (.cancelled(left), .cancelled(right)): left == right
                default: false
                }
            }
        }

        private typealias Outcome = Result<Input, ExecutionError<Failure>>
        private typealias Waiter = ExecutionWaiter<Input, Failure>
        private typealias Continuation = @Sendable (Input) async -> Plan

        private struct Storage {
            var state: State
            var initial: Plan?
            var continuation: Continuation?
            var response: Outcome?
            var task: Task<Void, Never>?
            var onFinish: (@Sendable () -> Void)?
            var waiters: [UUID: Waiter] = [:]

            // An already running candidate cannot wait for predecessor teardown.
            // Closing another scope must leave that standalone work alone too.
            var canBind: Bool { onFinish == nil && task == nil && !state.isTerminal }

            var outcome: Outcome? {
                switch state {
                case .idle, .running, .awaitingResume, .resuming: nil
                case .completed, .failed: response
                case .cancelled(let reason): .failure(.cancelled(reason))
                }
            }

            mutating func fail(_ error: ExecutionError<Failure>) {
                switch error {
                case .cancelled(let reason): state = .cancelled(reason)
                case .failed, .dependencyCycle:
                    response = .failure(error)
                    state = .failed(Hajime.Failure(error))
                }
            }
        }

        /// The stable name used for scope matching and timing both phases.
        public let name: String

        let id = UUID()
        private let lock: OSAllocatedUnfairLock<Storage>
        private let registrar = ObservationRegistrar()

        private init(_ name: String, initial: Plan?, continuation: Continuation?, response: Outcome? = nil) {
            self.name = name
            lock = OSAllocatedUnfairLock(initialState: Storage(
                state: initial == nil ? .awaitingResume : .idle,
                initial: initial, continuation: continuation, response: response
            ))
        }

        // A plain scoped plan has no external dependency. Its only prerequisite
        // for success is the return of its initial work.
        convenience init(plan: Plan) where Input == Void {
            self.init(plan.name, initial: plan, continuation: nil, response: .success(()))
        }

        /// Creates a shared callback value without an initial or continuation plan.
        ///
        /// Use a stable diagnostic name without user data. A `Resumable<Void>`
        /// can appear directly in a ``Plan`` or ``Bootstrap`` as a named step.
        public convenience init(_ name: String) {
            self.init(name, initial: nil, continuation: nil)
        }

        /// Builds the initial declarations once. A first read or scoped start runs the plan.
        public convenience init(
            _ name: String,
            @PlanBuilder<Plan, Failure> _ initial: () -> PlanBuilder<Plan, Failure>
        ) {
            self.init(name, initial: Plan(name, initial), continuation: nil)
        }

        /// Creates an operation already awaiting input, for example when restoring
        /// a pending request after relaunch. A success schedules the continuation.
        public convenience init(
            _ name: String,
            @PlanBuilder<Plan, Failure> resume: @isolated(any) @escaping @Sendable (Input) -> PlanBuilder<Plan, Failure>
        ) {
            self.init(name, initial: nil) { input in
                await Plan(name, built: resume(input))
            }
        }

        /// Runs an initial plan on first read or scoped start, then runs the
        /// continuation once both initial work and the callback succeed.
        public convenience init(
            _ name: String,
            @PlanBuilder<Plan, Failure> _ initial: () -> PlanBuilder<Plan, Failure>,
            @PlanBuilder<Plan, Failure> resume: @isolated(any) @escaping @Sendable (Input) -> PlanBuilder<Plan, Failure>
        ) {
            self.init(name, initial: Plan(name, initial)) { input in
                await Plan(name, built: resume(input))
            }
        }

        /// The current phase. Observing this property never starts a plan.
        public var state: State {
            registrar.access(self, keyPath: \.state)
            return lock.withLock { $0.state }
        }

        /// Starts initial work if needed and waits for the entire operation.
        ///
        /// All readers share the final input or error. Cancelling a reader removes
        /// just its wait, even if it was the last reader. A cancelled reader cannot
        /// start work or consume a cached result. An app task launched inside
        /// a step shares the self-wait guard until the operation returns.
        ///
        /// - Throws: An ``ExecutionError`` with a callback or plan failure, cancellation
        ///   reason or dependency cycle. Cancelling this reader leaves other readers active.
        public var value: Input {
            get async throws(ExecutionError<Failure>) {
                try await waitForSharedResult { key, waiter in
                    update { storage in
                        if Task.isCancelled { return .failure(.cancelled(.reader)) }
                        if let outcome = storage.outcome { return outcome }
                        if ExecutionOwner.current?.id == .operation(id) {
                            return .failure(.dependencyCycle)
                        }
                        storage.waiters[key] = waiter
                        startInitial(&storage)
                        return nil
                    }
                } remove: { key in
                    lock.withLock { $0.waiters.removeValue(forKey: key) }
                }
            }
        }

        /// Supplies the callback input synchronously.
        ///
        /// A successful input schedules the continuation once any initial
        /// plan succeeds. Await ``value`` for its completion.
        public func resume(returning input: Input) {
            receive(.success(input))
        }

        /// Supplies a callback failure. The first callback wins, including early
        /// delivery. An initial plan failure takes precedence over buffered input.
        public func resume(throwing error: Failure) {
            receive(.failure(.init(catching: error)))
        }

        /// Supplies the first callback result using the declared application error.
        public func resume(with result: Result<Input, Failure>) {
            receive(result.mapError(ExecutionError<Failure>.init(catching:)))
        }

        /// Accepts a concrete result at a heterogeneous callback boundary.
        public func resume<E: Error>(with result: Result<Input, E>) where Failure == any Error {
            receive(result.mapError(ExecutionError<Failure>.init(catching:)))
        }

        /// Ends pending waits and joins any running plan. Later callbacks are ignored.
        /// Calling this from the operation's own step requests cancellation without
        /// waiting for that step to return. The same applies to tasks it creates
        /// while its operation is active. Completed outcomes are preserved.
        public func cancel() async {
            let cancellation = prepareCancellation(.explicit)
            cancellation.deliver()
            if ExecutionOwner.current?.id != .operation(id) { await cancellation.task?.value }
        }

        func prepareCancellation(_ reason: CancellationReason, onlyIfBindable: Bool = false) -> OperationCancellation {
            let (task, publish) = prepareUpdate { storage -> Task<Void, Never>? in
                if onlyIfBindable, !storage.canBind { return nil }
                if !storage.state.isTerminal { storage.state = .cancelled(reason) }
                return storage.task
            }
            return OperationCancellation(task: task, publish: publish)
        }

        var isPending: Bool { lock.withLock { !$0.state.isTerminal } }

        // Only the owning scope serializes replacement. A candidate can be
        // claimed once. Notifications and cancellation handlers may reenter it.
        func bind(
            replacing previous: Resumable?, onFinish: @escaping @Sendable () -> Void
        ) -> (@Sendable () -> Void)? {
            lock.withLock { storage in
                guard storage.canBind else { return nil }
                storage.onFinish = onFinish
                let retired = previous?.prepareCancellation(.replaced)
                let changed = startInitial(&storage, after: retired?.task)
                return { [self] in
                    retired?.deliver()
                    if changed { notifyStateChanged() }
                }
            }
        }

        @discardableResult
        private func startInitial(_ storage: inout Storage, after prior: Task<Void, Never>? = nil) -> Bool {
            guard storage.task == nil, storage.initial != nil || prior != nil else { return false }
            let plan = storage.initial
            storage.initial = nil
            storage.state = .running
            storage.task = execute(after: prior) { plan }
            return true
        }

        var pendingWaiterCount: Int { lock.withLock { $0.waiters.count } }

        private func receive(_ response: Outcome) {
            update { storage in
                guard storage.response == nil, storage.outcome == nil else { return }
                storage.response = response
                advanceIfReady(&storage)
            }
        }

        // Only the operation owns these tasks. No reader awaits a task handle,
        // so a cancelled reader can leave without affecting the other readers.
        private func execute(
            after prior: Task<Void, Never>? = nil,
            _ build: @escaping @Sendable () async -> Plan?
        ) -> Task<Void, Never> {
            ExecutionOwner(.operation(id)).task { [self] in
                // Even a cancelled intermediate replacement must join its
                // predecessor before the next attempt can begin.
                await prior?.value
                guard isPending, !Task.isCancelled else {
                    finished(error: .cancelled(.explicit))
                    return
                }
                if let plan = await ExecutionOwner.scoped(build) {
                    do throws(ExecutionError<Failure>) {
                        try await plan.run()
                    } catch {
                        finished(error: error)
                        return
                    }
                }
                finished(error: nil)
            }
        }

        private func finished(error: ExecutionError<Failure>?) {
            update { storage in
                storage.task = nil
                guard !storage.state.isTerminal else { return }
                if let error {
                    storage.fail(error)
                } else if storage.state == .running {
                    storage.state = .awaitingResume
                    advanceIfReady(&storage)
                } else {
                    storage.state = .completed
                }
            }
        }

        // Both initial completion and callback delivery can satisfy the last
        // dependency. Decide which plan to launch under the same lock as registration.
        private func advanceIfReady(_ storage: inout Storage) {
            guard storage.state == .awaitingResume, let response = storage.response else { return }
            switch response {
            case .failure(let error):
                storage.fail(error)
            case .success(let input):
                guard let continuation = storage.continuation else {
                    storage.state = .completed
                    return
                }
                storage.continuation = nil
                storage.state = .resuming
                storage.task = execute { await continuation(input) }
            }
        }

        private func update<T: Sendable>(_ change: @Sendable (inout Storage) -> T) -> T {
            let (result, publish) = prepareUpdate(change)
            publish()
            return result
        }

        private func notifyStateChanged() {
            registrar.withMutation(of: self, keyPath: \.state) {}
        }

        // Separate the state transition from delivery so a scope can reserve a
        // successor atomically without invoking user code under either lock.
        private func prepareUpdate<T: Sendable>(
            _ change: @Sendable (inout Storage) -> T
        ) -> (T, @Sendable () -> Void) {
            let (result, changed, outcome, waiters, retained, finish) = lock.withLock { storage in
                let previous = storage.state
                // An initial failure can overwrite an early input. Keep it alive
                // through publication in case its deinit calls back into us.
                let buffered = storage.response
                let result = change(&storage)
                let changed = storage.state != previous
                let outcome = changed ? storage.outcome : nil
                // Release user captures and discarded input outside the lock.
                let retained = outcome == nil ? nil : (storage.initial, storage.continuation, buffered)
                var waiters: [UUID: Waiter] = [:]
                if outcome != nil {
                    swap(&waiters, &storage.waiters)
                    storage.initial = nil
                    storage.continuation = nil
                    if case .cancelled = storage.state { storage.response = nil }
                }
                let finish = storage.state.isTerminal && storage.task == nil ? storage.onFinish : nil
                if finish != nil { storage.onFinish = nil }
                return (result, changed, outcome, waiters, retained, finish)
            }
            return (result, { [self] in
                defer { withExtendedLifetime(retained) {} }
                finish?()
                if changed { notifyStateChanged() }
                if let outcome {
                    for waiter in waiters.values { waiter.resume(returning: outcome) }
                }
            })
        }
    }
}

extension Failable.Resumable where Input == Void {
    /// Completes a callback that carries no payload.
    public func resume() { resume(returning: ()) }
}
