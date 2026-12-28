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
final class Resumable<Input: Sendable>: Observable, Sendable {
    /// The observable phase. Equality includes cancellation reasons and ignores failure payloads.
    enum State: Equatable, Sendable {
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
        /// Cancelling a single reader leaves the operation's state unchanged.
        case cancelled(CancellationReason)

        /// Whether the outcome is permanent, even if cancellation cleanup is still running.
        var isTerminal: Bool {
            switch self {
            case .idle, .running, .awaitingResume, .resuming: false
            case .completed, .failed, .cancelled: true
            }
        }

        /// Compares phases and cancellation reasons, treating all failures as equal.
        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.running, .running), (.awaitingResume, .awaitingResume),
                 (.resuming, .resuming), (.completed, .completed), (.failed, .failed): true
            case let (.cancelled(left), .cancelled(right)): left == right
            default: false
            }
        }
    }

    private typealias Outcome = Result<Input, any Error>
    private typealias Waiter = CheckedContinuation<Input, any Error>
    private typealias Continuation = @Sendable (Input) async -> Plan

    private struct Binding: Sendable {
        let instrumentation: Instrumentation
        let onFinish: @Sendable (State) -> Void
    }

    private struct Storage {
        var state: State
        var initial: Plan?
        var continuation: Continuation?
        var response: Outcome?
        var task: Task<Void, Never>?
        var binding: Binding?
        var waiters: [UUID: Waiter] = [:]

        // An already running candidate cannot wait for predecessor teardown.
        // Closing another scope must leave that standalone work alone too.
        var canBind: Bool { binding == nil && task == nil && !state.isTerminal }

        var outcome: Outcome? {
            switch state {
            case .idle, .running, .awaitingResume, .resuming: nil
            case .completed: response
            case .failed(let failure): .failure(failure.error)
            case .cancelled(let reason): .failure(reason)
            }
        }

        mutating func fail(_ error: any Error) {
            switch error.operationError {
            case let reason as CancellationReason: state = .cancelled(reason)
            default: state = .failed(Hajime.Failure(error))
            }
        }
    }

    /// The stable name used for scope matching and timing both phases.
    let name: String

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

    // A rejection is the caller's cancellation, not a failure forwarded by
    // another operation. Preserve .reader and never retain the rejected plan.
    static func rejected(_ name: String, reason: CancellationReason) -> Resumable {
        let result = Resumable(name)
        result.prepareCancellation(reason).deliver()
        return result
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
    convenience init(_ name: String) {
        self.init(name, initial: nil, continuation: nil)
    }

    /// Builds the initial declarations once. A first read or scoped start runs the plan.
    convenience init(
        _ name: String,
        @PlanBuilder<Plan> _ initial: () -> PlanBuilder<Plan>
    ) {
        self.init(name, initial: Plan(name, initial), continuation: nil)
    }

    /// Creates an operation already awaiting input, for example when restoring
    /// a pending request after relaunch. A success schedules the continuation.
    convenience init(
        _ name: String,
        @PlanBuilder<Plan> resume: @isolated(any) @escaping @Sendable (Input) -> PlanBuilder<Plan>
    ) {
        self.init(name, initial: nil) { input in
            await Plan(name, built: resume(input))
        }
    }

    /// Runs an initial plan on first read or scoped start, then runs the
    /// continuation once both initial work and the callback succeed.
    convenience init(
        _ name: String,
        @PlanBuilder<Plan> _ initial: () -> PlanBuilder<Plan>,
        @PlanBuilder<Plan> resume: @isolated(any) @escaping @Sendable (Input) -> PlanBuilder<Plan>
    ) {
        self.init(name, initial: Plan(name, initial)) { input in
            await Plan(name, built: resume(input))
        }
    }

    /// The current phase. Observing this property never starts a plan.
    var state: State {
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
    /// - Throws: The original callback or plan failure, ``CancellationReason`` or
    ///   ``Hajime/DependencyCycle`` for a direct self-wait. Cancelling this
    ///   reader throws ``CancellationReason/reader`` and leaves other readers active.
    var value: Input {
        get async throws {
            try await waitForSharedResult { key, waiter in
                update { storage in
                    if Task.isCancelled { return .failure(CancellationReason.reader) }
                    if let outcome = storage.outcome { return outcome }
                    if ExecutionOwner.current?.id == .operation(id) {
                        return .failure(Hajime.DependencyCycle())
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
    func resume(returning input: Input) {
        receive(.success(input))
    }

    /// Supplies a callback failure. The first callback wins, including early
    /// delivery. An initial plan failure takes precedence over buffered input.
    /// Forwarding another reader's cancellation or Swift cancellation ends
    /// the operation with ``CancellationReason/explicit``.
    func resume(throwing error: any Error) {
        receive(.failure(error))
    }

    /// Supplies a callback result with an inferred or erased error type.
    func resume(with result: Result<Input, any Error>) {
        receive(result)
    }

    /// Supplies a typed callback result, following the same first-delivery rule
    /// as ``resume(returning:)`` and ``resume(throwing:)``.
    func resume<Failure: Error>(with result: Result<Input, Failure>) {
        receive(result.mapError { $0 as any Error })
    }

    /// Ends pending waits and joins any running plan. Later callbacks are ignored.
    /// Calling this from the operation's own step requests cancellation without
    /// waiting for that step to return. The same applies to tasks it creates
    /// while its operation is active. Completed outcomes are preserved.
    func cancel() async {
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
        replacing previous: Resumable?, instrumentation: Instrumentation,
        onFinish: @escaping @Sendable (State) -> Void
    ) -> (@Sendable () -> Void)? {
        lock.withLock { storage in
            guard storage.canBind else { return nil }
            storage.binding = Binding(instrumentation: instrumentation, onFinish: onFinish)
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
        storage.task = execute(storage.binding, after: prior) { plan }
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
        _ binding: Binding?, after prior: Task<Void, Never>? = nil,
        _ build: @escaping @Sendable () async -> Plan?
    ) -> Task<Void, Never> {
        ExecutionOwner(.operation(id)).task { [self] in
            // Even a cancelled intermediate replacement must join its
            // predecessor before the next attempt can begin.
            await prior?.value
            do {
                // A scope can settle this attempt before delivering Task.cancel().
                guard isPending else { throw CancellationError() }
                try Task.checkCancellation()
                if let plan = await ExecutionOwner.scoped(build) {
                    try await plan.run(instrumentation: binding?.instrumentation ?? .automatic)
                }
                finished(error: nil)
            } catch {
                finished(error: error)
            }
        }
    }

    private func finished(error: (any Error)?) {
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
            storage.task = execute(storage.binding) { await continuation(input) }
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
        let (result, changed, outcome, waiters, retained, finish, state) = lock.withLock { storage in
            let previous = storage.state
            let result = change(&storage)
            let changed = storage.state != previous
            let outcome = changed ? storage.outcome : nil
            // Release user captures and discarded input outside the lock.
            let retained = outcome == nil ? nil : (storage.initial, storage.continuation, storage.response)
            var waiters: [UUID: Waiter] = [:]
            if outcome != nil {
                swap(&waiters, &storage.waiters)
                storage.initial = nil
                storage.continuation = nil
                if storage.state != .completed { storage.response = nil }
            }
            let finish = storage.state.isTerminal && storage.task == nil ? storage.binding : nil
            if finish != nil { storage.binding = nil }
            return (result, changed, outcome, waiters, retained, finish, storage.state)
        }
        return (result, { [self] in
            defer { withExtendedLifetime(retained) {} }
            finish?.onFinish(state)
            if changed { notifyStateChanged() }
            if let outcome {
                for waiter in waiters.values { waiter.resume(with: outcome) }
            }
        })
    }
}

extension Resumable where Input == Void {
    /// Completes a callback that carries no payload.
    func resume() { resume(returning: ()) }
}
