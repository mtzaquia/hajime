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

/// Shared by a visible cycle and an anonymous, single-caller operation.
/// The task that delivers completion is never one of the jobs it has to join.
@MainActor final class WorkLifetime {
    // An operation key never competes with a swappable cycle's business ID.
    enum Identity: Hashable {
        case cycle(Key)
        case interaction(AnyHashable)
        case independent(ObjectIdentifier)
    }

    private let key: Identity?
    var identity: Identity { key ?? .independent(ObjectIdentifier(self)) }
    private var predecessor: Task<Void, Never>?
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private(set) var started = false
    private var closed = false
    private(set) var completion: Task<Void, Never>?

    init(_ key: Identity?) {
        self.key = key
    }

    func follow(_ previous: WorkLifetime?, under parent: WorkLifetime) {
        predecessor = previous?.completion ?? parent.predecessor
    }

    @discardableResult
    func launch(
        priority: TaskPriority? = nil,
        _ body: @escaping @MainActor @Sendable () async -> Void
    ) -> Task<Void, Never>? {
        guard !closed else { return nil }
        let token = UUID()
        let prior = predecessor
        let task = Task(priority: priority) {
            defer { jobs[token] = nil }
            await prior?.value
            guard !closed, !Task.isCancelled else { return }
            predecessor = nil
            started = true
            await body()
        }
        jobs[token] = task
        return task
    }

    /// Keep a stable join target through cleanup, even if replaced before starting.
    func complete(_ body: @escaping @MainActor () async -> Void) {
        precondition(completion == nil)
        completion = Task {
            await body()
            completion = nil
        }
    }

    func cancel() {
        closed = true
        for task in jobs.values { task.cancel() }
    }

    typealias Cleanup = @Sendable (Outcome) async -> Void

    /// The caller decides when to run cleanup. A reply can need dismissal to
    /// let initiation return, while a cycle releases resources after joining.
    func join() async {
        closed = true
        for task in jobs.values { await task.value }
        await predecessor?.value
        predecessor = nil
    }
}
