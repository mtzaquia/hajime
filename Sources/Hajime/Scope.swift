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

/// Owns related plans and callback operations until they finish or the scope closes.
///
/// Keep one scope for the lifetime of a session or feature. Beginning an
/// operation schedules its initial work without requiring a reader. Standalone
/// resumables and bootstrap attempts have independent lifetimes.
///
/// ``cancel()`` closes the scope permanently. Releasing it also requests
/// cancellation. Await cancellation before disposing shared resources.
public final class Scope: Sendable {
    /// How to handle work with the same failure type. Plans match by explicit
    /// name or by their original unnamed declaration. Resumables match separately
    /// by name and input type.
    public enum Policy: Sendable {
        /// Run separately. Independent operations never participate in matching.
        case independent
        /// Cancel the matching attempt and wait for its work before starting the new one.
        case replace
        /// Return the matching pending attempt, leaving the unused candidate untouched.
        case reuse
    }

    private enum Key: Hashable {
        case plan(PlanIdentity, ObjectIdentifier)
        case callback(String, ObjectIdentifier)
    }

    private typealias Publication = @Sendable () -> Void

    private struct Storage {
        var closed = false
        var members: [UUID: any ScopedOperation] = [:]
        var current: [Key: UUID] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: Storage())

    /// Creates an open scope with no operations.
    public init() {}

    deinit { _ = close() }

    /// Runs a plan owned by this scope and waits for its outcome.
    ///
    /// The builder accepts heterogeneous failures. Pass a typed plan directly
    /// to ``run(_:policy:)`` to preserve its failure type.
    /// The builder declares work on the caller's actor. Put side effects in
    /// steps because reuse may select an existing plan. Cancellation of one
    /// caller only ends its wait. Replacement cancels the previous plan and
    /// waits for its work to return before starting the new plan.
    ///
    /// - Parameters:
    ///   - name: A stable name without user data, used for matching and timing.
    ///   - policy: Whether to run independently, replace a match or reuse one.
    ///   - content: Steps or an existing plan to execute.
    /// - Throws: An ``ExecutionError`` with a plan failure, cancellation reason
    ///   or dependency cycle if a plan tries to reuse itself.
    public nonisolated(nonsending) func run(
        _ name: String, policy: Policy = .independent,
        @PlanBuilder<Plan, any Error> _ content: () -> PlanBuilder<Plan, any Error>
    ) async throws(ExecutionError<any Error>) {
        if Task.isCancelled { throw .cancelled(.reader) }
        try await run(Plan(name, content), policy: policy)
    }

    /// Submits an existing plan to this scope and waits for the selected execution.
    ///
    /// A named plan matches work with the same name and failure type. Inline
    /// work uses `any Error`. An unnamed plan matches only copies of itself. Cancelling
    /// a caller ends its wait while the scope continues to own the work.
    ///
    /// - Parameters:
    ///   - plan: The plan to run without rebuilding its declarations.
    ///   - policy: Whether to run independently, replace a match or reuse one.
    /// - Throws: An ``ExecutionError`` with a plan failure, cancellation reason
    ///   or dependency cycle if a plan tries to reuse itself.
    public nonisolated(nonsending) func run<Failure>(
        _ plan: Failable<Failure>.Plan, policy: Policy = .independent
    ) async throws(ExecutionError<Failure>) {
        if Task.isCancelled { throw .cancelled(.reader) }
        let operation = Failable<Failure>.Resumable<Void>(plan: plan)
        let key = Key.plan(plan.identity, ObjectIdentifier(Failure.self))
        let selected = select(operation, policy: policy, matching: key)
        try await selected.value
    }

    /// Binds an operation to this scope and schedules its initial plan.
    ///
    /// Pass a fresh instance for each attempt. A replacement can receive
    /// callbacks while its predecessor returns. Deliver callbacks to the
    /// returned operation and correlate external responses with their requests.
    /// A closed scope cancels new candidates. Beginning an already bound or
    /// terminal operation does not restart it. An already running standalone
    /// plan cannot be adopted or replace a member mid-execution.
    ///
    /// - Parameters:
    ///   - operation: The candidate to start and retain until teardown finishes.
    ///   - policy: Whether to run independently, replace a match or reuse one.
    /// - Returns: The selected operation, which may be an existing instance for `.reuse`.
    @discardableResult
    public func begin<Failure, Input: Sendable>(
        _ operation: Failable<Failure>.Resumable<Input>, policy: Policy = .independent
    ) -> Failable<Failure>.Resumable<Input> {
        let key = Key.callback(operation.name, ObjectIdentifier(type(of: operation)))
        return select(operation, policy: policy, matching: key)
    }

    private func select<Failure, Input>(
        _ operation: Failable<Failure>.Resumable<Input>, policy: Policy, matching match: Key
    ) -> Failable<Failure>.Resumable<Input> {
        let id = operation.id
        let key = policy == .independent ? nil : match
        let (selected, publish) = lock.withLock { storage -> (Failable<Failure>.Resumable<Input>, Publication?) in
            guard !storage.closed else {
                let rejection = operation.prepareCancellation(.scopeEnded, onlyIfBindable: true)
                return (operation, { rejection.deliver() })
            }
            guard storage.members[id] == nil else { return (operation, nil) }
            let previous = key.flatMap { storage.current[$0] }
                .flatMap { storage.members[$0] as? Failable<Failure>.Resumable<Input> }
            if policy == .reuse, let previous, previous.isPending {
                return (previous, nil)
            }
            let publish = operation.bind(replacing: previous) { [weak self] in
                self?.remove(id, key: key)
            }
            if publish != nil {
                storage.members[id] = operation
                if let key { storage.current[key] = id }
            }
            return (operation, publish)
        }
        publish?()
        return selected
    }

    /// Permanently closes the scope, cancels all members and awaits their teardown.
    ///
    /// All members receive cancellation before this call waits for any of them.
    /// From a member's own work, the call only requests cancellation to avoid
    /// waiting on itself. Call again from outside to join outstanding work.
    public func cancel() async {
        let cancellations = close()
        if case .operation(let caller) = ExecutionOwner.current?.id, cancellations[caller] != nil { return }
        for cancellation in cancellations.values { await cancellation.task?.value }
    }

    // Mark every outcome before observers or cancellation handlers can
    // synchronously deliver a callback to another member.
    private func close() -> [UUID: OperationCancellation] {
        let cancellations = lock.withLock {
            $0.closed = true
            return $0.members.mapValues { $0.prepareCancellation(.scopeEnded, onlyIfBindable: false) }
        }
        for cancellation in cancellations.values { cancellation.deliver() }
        return cancellations
    }

    func waiterCount(forPlan name: String) -> Int {
        lock.withLock { storage in
            guard let id = storage.current[.plan(.named(name), ObjectIdentifier((any Error).self))] else { return 0 }
            return (storage.members[id] as? Resumable<Void>)?.pendingWaiterCount ?? 0
        }
    }

    private func remove(_ id: UUID, key: Key?) {
        let removed = lock.withLock { storage in
            if let key, storage.current[key] == id { storage.current[key] = nil }
            return storage.members.removeValue(forKey: id)
        }
        withExtendedLifetime(removed) {}
    }
}

struct OperationCancellation: Sendable {
    let task: Task<Void, Never>?
    let publish: @Sendable () -> Void

    func deliver() {
        task?.cancel()
        publish()
    }
}

private protocol ScopedOperation: Sendable {
    func prepareCancellation(_ reason: CancellationReason, onlyIfBindable: Bool) -> OperationCancellation
}

extension Failable.Resumable: ScopedOperation {}
