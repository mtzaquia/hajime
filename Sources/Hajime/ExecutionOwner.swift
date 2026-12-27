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

/// Why shared work ended before completing.
///
/// A scoped plan throws this error when the work is cancelled. Cancelling
/// only the caller's wait throws Swift's `CancellationError` instead.
/// A cancelled resumable stores the same reason in its observable state.
public enum CancellationReason: Error, Equatable, Sendable {
    /// The operation was cancelled explicitly or its work reported cancellation.
    case explicit
    /// A matching replacement superseded this attempt.
    case replaced
    /// The owning scope closed or rejected work after closure.
    case scopeEnded
}

extension Error {
    var isHajimeCancellation: Bool { self is CancellationError || self is CancellationReason }
}

extension Hajime {
    /// A step tried to await its own resumable or reuse its own scoped plan.
    public struct DependencyCycle: Error, Sendable {}
}

// A new owner replaces the caller's identity. Inline plans inherit it.
// Released groups still belong to their boot attempt for cancellation.
struct ExecutionOwner: Sendable {
    // A Task created by app code copies task locals. Its self-wait guard
    // expires when the originating closure returns, even if it entered a
    // nested plan in the meantime. Structured children finish within the scope.
    private final class Invocation: Sendable {
        let owner: ExecutionOwner
        let parent: Invocation?
        let active = OSAllocatedUnfairLock(initialState: true)

        init(_ owner: ExecutionOwner, parent: Invocation?) {
            self.owner = owner
            self.parent = parent
        }

        var isActive: Bool {
            active.withLock { $0 } && (parent?.isActive ?? true)
        }
    }

    @TaskLocal private static var scope: Invocation?

    static var current: ExecutionOwner? {
        guard let scope, scope.isActive else { return nil }
        return scope.owner
    }

    static func scoped<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        guard let owner = current else { return try await operation() }
        return try await owner.run(parent: scope, operation)
    }

    private func run<T: Sendable>(
        parent: Invocation?, _ operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        let scope = Invocation(self, parent: parent)
        defer { scope.active.withLock { $0 = false } }
        return try await Self.$scope.withValue(scope) { try await operation() }
    }

    enum ID: Equatable {
        case boot(BootRunID)
        case operation(UUID)
    }

    let id: ID
    // An app task spawned by a step can inherit this marker and outlive
    // the run. It must not keep the group's progress subscriptions alive.
    private(set) weak var group: BackgroundGroup?

    init(_ id: ID, group: BackgroundGroup? = nil) {
        self.id = id
        self.group = group
    }

    func run(_ work: @Sendable () async throws -> Void) async rethrows {
        try await run(parent: nil, work)
    }

    func task(_ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        Task { await run(work) }
    }
}

// Registration and removal must use the same owner lock. Check cancellation
// again inside registration to cover cancellation just before insertion.
func waitForSharedResult<Value: Sendable>(
    register: @Sendable (UUID, CheckedContinuation<Value, any Error>) -> Result<Value, any Error>?,
    remove: @Sendable (UUID) -> CheckedContinuation<Value, any Error>?
) async throws -> Value {
    try Task.checkCancellation()
    let id = UUID()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { waiter in
            if let result = register(id, waiter) { waiter.resume(with: result) }
        }
    } onCancel: {
        remove(id)?.resume(throwing: CancellationError())
    }
}
