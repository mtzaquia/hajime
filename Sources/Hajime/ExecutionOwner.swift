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

    let id: UUID
    private let required: Bool
    private let budget: Budget?
    var blocks: Bool { required && budget?.released != true }

    init(_ id: UUID, required: Bool = false, budget: Budget? = nil) {
        self.id = id
        self.required = required
        self.budget = budget
    }

    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async rethrows -> T {
        try await run(parent: nil, work)
    }
}
