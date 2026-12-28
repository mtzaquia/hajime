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
final class Scope: Sendable {
    typealias Policy = Hajime.Policy

    private enum Key: Hashable {
        case plan(Plan.Identity)
        case callback(String, ObjectIdentifier)
    }

    private struct Storage {
        var closed = false
        var members: [UUID: any ScopedOperation] = [:]
        var current: [Key: UUID] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: Storage())

    private let instrumentation: Instrumentation
    private let predecessor: Task<Void, Never>?
    private let warn: @Sendable (HajimeWarning) -> Void

    /// Creates an open scope with one timing configuration for its work.
    ///
    /// - Parameters:
    ///   - instrumentation: Shared by each selected operation and its phases.
    ///   - predecessor: Cleanup of a replaced cycle, independent of startup readiness.
    ///   - warn: Reports a submitted plan's failure once, regardless of readers.
    init(
        instrumentation: Instrumentation = .automatic,
        after predecessor: Task<Void, Never>? = nil,
        warn: @escaping @Sendable (HajimeWarning) -> Void = { hajimeLog.hajimeWarning($0) }
    ) {
        self.instrumentation = instrumentation
        self.predecessor = predecessor
        self.warn = warn
    }

    deinit { _ = close() }

    /// Make the selection synchronously. A stale caller must never replace
    /// a newer submission after the caller has already been cancelled.
    func submit(_ plan: Plan, policy: Policy = .independent) -> Resumable<Void> {
        if Task.isCancelled { return .rejected(plan.name, reason: .reader) }
        return select(Resumable<Void>(plan: plan), policy: policy, matching: .plan(plan.identity))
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
    /// - Returns: The operation to read and resume. With `.reuse`, this can be
    ///   an existing instance. The unused candidate remains unbound.
    func begin<Input: Sendable>(
        _ operation: Resumable<Input>, policy: Policy = .independent
    ) -> Resumable<Input> {
        select(operation, policy: policy, matching: .callback(operation.name, ObjectIdentifier(Input.self)))
    }

    private func select<Input>(
        _ operation: Resumable<Input>, policy: Policy, matching match: Key
    ) -> Resumable<Input> {
        let id = operation.id
        let key = policy == .independent ? nil : match
        let (selected, publish) = lock.withLock { storage -> (Resumable<Input>, (@Sendable () -> Void)?) in
            guard !storage.closed else {
                let rejection = operation.prepareCancellation(.scopeEnded, onlyIfBindable: true)
                return (operation, { rejection.deliver() })
            }
            guard storage.members[id] == nil else { return (operation, nil) }
            let previous = key.flatMap { storage.current[$0] }
                .flatMap { storage.members[$0] as? Resumable<Input> }
            if policy == .reuse, let previous, previous.isPending {
                return (previous, nil)
            }
            let publish = operation.bind(replacing: previous, after: predecessor, instrumentation: instrumentation) {
                [weak self, warn, name = operation.name] state in
                self?.remove(id, key: key)
                if case .plan = match, case .failed(let failure) = state {
                    warn(.planFailure(name: name, errorType: failure.errorType))
                }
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
    func cancel() async {
        let cancellations = close()
        if case .operation(let caller) = ExecutionOwner.current?.id, cancellations[caller] != nil { return }
        for cancellation in cancellations.values { await cancellation.task?.value }
    }

    // Mark every outcome before observers or cancellation handlers can
    // synchronously deliver a callback to another member.
    func close() -> [UUID: OperationCancellation] {
        let cancellations = lock.withLock {
            $0.closed = true
            return $0.members.mapValues { $0.prepareCancellation(.scopeEnded, onlyIfBindable: false) }
        }
        for cancellation in cancellations.values { cancellation.deliver() }
        return cancellations
    }

    func contains(_ id: UUID) -> Bool {
        lock.withLock { $0.members[id] != nil }
    }

    func waiterCount(forPlan name: String) -> Int {
        lock.withLock { storage in
            guard let id = storage.current[.plan(.named(name))] else { return 0 }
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

extension Resumable: ScopedOperation {}
