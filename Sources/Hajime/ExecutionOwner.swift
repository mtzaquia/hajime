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

// A child task inherits task locals. Expire the self-wait guard when
// the originating operation returns, including for escaped tasks.
struct ExecutionOwner: Sendable {
    private final class Invocation: Sendable {
        let owner: ExecutionOwner
        let active = OSAllocatedUnfairLock(initialState: true)

        init(_ owner: ExecutionOwner) { self.owner = owner }
    }

    @TaskLocal private static var scope: Invocation?

    static var current: ExecutionOwner? {
        guard let scope, scope.active.withLock({ $0 }) else { return nil }
        return scope.owner
    }

    // A synchronous observer can schedule its own tasks. Those tasks never
    // participate in the work that the observer is measuring.
    static func observing<T>(_ body: () -> T) -> T {
        $scope.withValue(nil, operation: body)
    }

    // Interactions belong to their receivers as well as the originating
    // operation. Both must avoid joining themselves during a nested stop.
    private var receivers: Set<UUID> = []

    private var interactionSlots: Set<UUID> = []

    static func interaction(on id: UUID, slot: UUID) throws -> Self {
        var owner = current ?? Self(id)
        // A handler or its cleanup cannot wait behind its own replacement.
        if !owner.interactionSlots.insert(slot).inserted { throw DependencyCycle() }
        if owner.id != id { owner.receivers.insert(id) }
        return owner
    }

    // A reply may be stopped from its own handler or cleanup, including a nested call.
    var containsCaller: Bool {
        guard let caller = Self.current else { return false }
        return interactionSlots.isSubset(of: caller.interactionSlots)
    }

    func belongs(to id: UUID) -> Bool { self.id == id || receivers.contains(id) }

    let id: UUID
    private let required: Bool
    private let budget: Budget?
    var blocks: Bool { required && budget?.released != true }

    init(_ id: UUID, required: Bool = false, budget: Budget? = nil) {
        self.id = id
        self.required = required
        self.budget = budget
    }

    // Keep the current task when its priority already matches. Otherwise a
    // structured child inherits cancellation from startup or its parallel branch.
    func run<T: Sendable>(
        priority: TaskPriority, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        if priority == Task.currentPriority { return try await run(work) }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(priority: priority) { try await run(work) }
            // addTask always creates one child, including on a cancelled task.
            return try await group.next()!
        }
    }

    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async rethrows -> T {
        let invocation = Invocation(self)
        defer { invocation.active.withLock { $0 = false } }
        return try await Self.$scope.withValue(invocation) { try await work() }
    }
}
