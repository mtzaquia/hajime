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

/// Why execution or an individual wait ended early.
public enum CancellationReason: Error, Equatable, Sendable {
    /// The current caller's task was cancelled. Shared work can still be active.
    /// Forwarding this outcome through a step or callback reports ``explicit``.
    case reader
    /// The owner cancelled the operation or the work reported cancellation.
    case explicit
    /// A matching replacement superseded this attempt.
    case replaced
    /// The owning scope closed or rejected work after closure.
    case scopeEnded
}

extension Hajime {
    /// An execution tried to wait for itself, including by reusing its own scoped plan.
    public struct DependencyCycle: Error, Sendable {}

    /// Recognizes both Swift task cancellation and every Hajime cancellation reason.
    public static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || error is CancellationReason
    }
}

extension Error {
    // Only the caller whose task was cancelled gets .reader. Reporting that
    // cancellation through another operation ends the receiving work.
    var operationError: any Error {
        if self is CancellationError || self as? CancellationReason == .reader {
            return CancellationReason.explicit
        }
        return self
    }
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

    // A synchronous observer can schedule its own tasks. Those tasks never
    // participate in the work that the observer is measuring.
    static func observing<T>(_ body: () -> T) -> T {
        $scope.withValue(nil, operation: body)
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
    if Task.isCancelled { throw CancellationReason.reader }
    let id = UUID()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { waiter in
            if let result = register(id, waiter) { waiter.resume(with: result) }
        }
    } onCancel: {
        remove(id)?.resume(throwing: CancellationReason.reader)
    }
}
