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
public enum CancellationReason: Equatable, Sendable {
    /// The caller cancelled its own task. Shared work can still be active.
    case reader
    /// The owner cancelled the operation or the work reported cancellation.
    case explicit
    /// A matching replacement superseded this attempt.
    case replaced
    /// The owning scope closed or rejected work after closure.
    case scopeEnded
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
func waitForSharedResult<Value: Sendable, Failure: Error>(
    register: @Sendable (UUID, ExecutionWaiter<Value, Failure>) -> Result<Value, ExecutionError<Failure>>?,
    remove: @Sendable (UUID) -> ExecutionWaiter<Value, Failure>?
) async throws(ExecutionError<Failure>) -> Value {
    if Task.isCancelled { throw .cancelled(.reader) }
    let id = UUID()
    let result = await withTaskCancellationHandler {
        await withCheckedContinuation { waiter in
            if let result = register(id, waiter) { waiter.resume(returning: result) }
        }
    } onCancel: {
        remove(id)?.resume(returning: .failure(.cancelled(.reader)))
    }
    return try result.get()
}

typealias ExecutionWaiter<Value, Failure: Error> = CheckedContinuation<Result<Value, ExecutionError<Failure>>, Never>
