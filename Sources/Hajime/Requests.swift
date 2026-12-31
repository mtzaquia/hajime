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

/// An application capability with a single typed answer.
public protocol Request: Sendable {
    associatedtype Answer: Sendable = Void
}

/// No handler was registered, or a handler released its last reply without answering.
public enum RequestError: Error, Equatable { case unhandled, abandoned }

/// Nearest registration wins, even during startup.
public struct RequestHandlers<C: Cycle>: Sendable {
    var entries: [ObjectIdentifier: @Sendable (Execution<C>, any Sendable, any Sendable) async throws -> Void] = [:]

    /// Register a handler receiving the reply alone.
    public static func handle<R: Request>(
        _ type: R.Type,
        _ body: @escaping @isolated(any) @Sendable (Reply<R.Answer>) async throws -> Void
    ) -> Self { Self().handle(type, body) }

    /// Register a handler receiving the input and reply.
    public static func handle<R: Request>(
        _ type: R.Type,
        _ body: @escaping @isolated(any) @Sendable (R, Reply<R.Answer>) async throws -> Void
    ) -> Self { Self().handle(type, body) }

    /// Register a handler receiving the provider's execution, input and reply.
    public static func handle<R: Request>(
        _ type: R.Type,
        _ body: @escaping @isolated(any) @Sendable (Execution<C>, R, Reply<R.Answer>) async throws -> Void
    ) -> Self { Self().handle(type, body) }

    /// Register a handler receiving the reply alone.
    public func handle<R: Request>(
        _ type: R.Type,
        _ body: @escaping @isolated(any) @Sendable (Reply<R.Answer>) async throws -> Void
    ) -> Self { handle(type) { _, _, reply in try await body(reply) } }

    /// Register a handler receiving the input and reply.
    public func handle<R: Request>(
        _ type: R.Type,
        _ body: @escaping @isolated(any) @Sendable (R, Reply<R.Answer>) async throws -> Void
    ) -> Self { handle(type) { _, input, reply in try await body(input, reply) } }

    /// Register a handler receiving the provider's execution, input and reply.
    public func handle<R: Request>(
        _ type: R.Type,
        _ body: @escaping @isolated(any) @Sendable (Execution<C>, R, Reply<R.Answer>) async throws -> Void
    ) -> Self {
        var copy = self
        let key = ObjectIdentifier(type)
        precondition(entries[key] == nil, "Duplicate request registration")
        copy.entries[key] = { owner, input, reply in
            try await body(owner, input as! R, reply as! Reply<R.Answer>)
        }
        return copy
    }
}

@MainActor @Observable final class Interaction<Answer: Sendable>: ExecutionStorage {
    typealias Definition = Result<Answer, any Error>
    let answers: AnswerChannel<Answer>
    let owner: ExecutionOwner
    let work: WorkLifetime
    private(set) var outcome: Outcome?
    private(set) var isTerminal = false

    init(owner: ExecutionOwner, answers: AnswerChannel<Answer>, work: WorkLifetime) {
        self.owner = owner
        self.answers = answers
        self.work = work
    }

    func release() { answers.reserve(.failure(RequestError.abandoned)) }

    func stop() async {
        answers.withdraw(CancellationReason.explicit)
        if !owner.containsCaller { await work.completion?.value }
    }

    // Setup can still be presenting a sheet when cancellation arrives. The
    // second side to arrive runs cleanup, always outside the lock.
    private enum Hook {
        case open
        case registered(WorkLifetime.Cleanup)
        case stopping(Outcome)
        case consumed(Task<Void, Never>?)
    }
    private nonisolated let hook = OSAllocatedUnfairLock(initialState: Hook.open)

    nonisolated func register(_ cleanup: @escaping WorkLifetime.Cleanup) {
        let late: Outcome? = hook.withLock { state in
            switch state {
            case .open:
                state = .registered(cleanup)
                return nil
            case .stopping(let outcome):
                state = .consumed(nil)
                return outcome
            default: preconditionFailure("Only one reply cleanup is allowed")
            }
        }
        if let late {
            let task = Task { [owner] in await owner.run { await cleanup(late) } }
            hook.withLock { $0 = .consumed(task) }
        }
    }

    private func stop(with outcome: Outcome) async {
        self.outcome = outcome
        let cleanup: WorkLifetime.Cleanup? = hook.withLock { state in
            if case .registered(let cleanup) = state {
                state = .consumed(nil)
                return cleanup
            }
            state = .stopping(outcome)
            return nil
        }
        if let cleanup { await owner.run { await cleanup(outcome) } }
        await work.join()
        // Joining setup guarantees that any late registration has returned.
        if case .consumed(let task) = hook.withLock({ $0 }) { await task?.value }
        isTerminal = true
    }

    func run(
        _ handler: @escaping @Sendable (Interaction<Answer>) async throws -> Void,
        deadline: ContinuousClock.Instant?, deliver: (Result<Answer, any Error>) -> Void
    ) async {
        work.launch { [self] in
            guard answers.isOpen else { return }
            if let deadline, deadline <= .now {
                answers.withdraw(Timeout())
                return
            }
            do {
                try await owner.run { [self] in
                    guard answers.isOpen else { return }
                    try await handler(self)
                }
                answers.prepared()
            } catch {
                answers.withdraw(error)
            }
        }
        let timer = deadline.map { limit in
            Task { [answers] in
                try await Task.sleep(until: limit, clock: .continuous)
                answers.withdraw(Timeout())
            }
        }
        let reply = await answers.result()
        timer?.cancel()
        let outcome: Outcome
        switch reply {
        case .success: outcome = .finished
        case .failure(let error):
            work.cancel()
            outcome = Outcome(failure: error)
        }

        // If still queued, release this caller immediately. Its lifetime still
        // joins the predecessor for the next replacement and parent shutdown.
        let started = work.started
        if !started { deliver(reply) }
        await stop(with: outcome)
        if started { deliver(reply) }
    }
}

extension CycleNode {
    typealias Handler = @Sendable (any Sendable, any Sendable) async throws -> Void
    func handler(_ key: ObjectIdentifier) -> Handler? {
        requests[key] ?? parent?.handler(key)
    }
}

extension Execution where Definition: Cycle {
    /// Ask the nearest registered handler on this execution or an ancestor.
    /// Cancelling the caller withdraws the interaction and joins cleanup.
    public func request<R: Request>(_ input: R, timeout: Duration? = nil) async throws -> R.Answer {
        guard !node.closed else { throw CancellationReason.parentStopped }
        guard let handler = node.handler(ObjectIdentifier(R.self)) else { throw RequestError.unhandled }
        return try await interact(name: String(describing: R.self), key: nil, timeout: timeout) { context in
            try await handler(input, Reply(context))
        }
    }

    /// Run local work until it returns or the caller or cycle cancels it.
    /// Both forms of `perform` share keys on this execution, across answer types.
    /// A replacement waits for cleanup. The timeout includes time spent in the queue.
    public func perform<Answer: Sendable>(
        key: (any Hashable & Sendable)? = nil, timeout: Duration? = nil,
        _ operation: @escaping @isolated(any) @Sendable () async throws -> Answer
    ) async throws -> Answer {
        try await interact(name: "Operation", key: key, timeout: timeout) { context in
            let answer = try await operation()
            context.answers.reserve(.success(answer))
        }
    }

    /// Start a callback and await its reply. Retain the execution until the SDK
    /// answers. Register cleanup with `onStop` before returning from setup.
    ///
    /// The same key replaces either form of `perform`. The first accepted
    /// withdrawal wins. The caller waits for setup and cleanup to return.
    public func perform<Answer: Sendable>(
        key: (any Hashable & Sendable)? = nil, timeout: Duration? = nil,
        _ handler: @escaping @isolated(any) @Sendable (Reply<Answer>) async throws -> Void
    ) async throws -> Answer {
        try await callback(key: key, timeout: timeout, handler: handler)
    }

    /// Perform a callback with no result. Call `finish()` to signal success.
    public func perform(
        key: (any Hashable & Sendable)? = nil, timeout: Duration? = nil,
        _ handler: @escaping @isolated(any) @Sendable (Reply<Void>) async throws -> Void
    ) async throws {
        try await callback(key: key, timeout: timeout, handler: handler)
    }

    private func callback<Answer: Sendable>(
        key: (any Hashable & Sendable)?, timeout: Duration?,
        handler: @escaping @isolated(any) @Sendable (Reply<Answer>) async throws -> Void
    ) async throws -> Answer {
        try await interact(name: "Callback", key: key, timeout: timeout) { context in
            try await handler(Reply(context))
        }
    }

    private func interact<Answer: Sendable>(
        name: String, key: (any Hashable & Sendable)?, timeout: Duration?,
        handler: @escaping @Sendable (Interaction<Answer>) async throws -> Void
    ) async throws -> Answer {
        guard !node.closed else { throw CancellationReason.parentStopped }
        if Task.isCancelled { throw CancellationReason.reader }
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        let span = node.timing.begin(.request(name: name))
        let answers = AnswerChannel<Answer>()
        let operationKey = key.map { AnyHashable($0) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let deliver: @MainActor (Result<Answer, any Error>) -> Void = { reply in
                    switch reply {
                    case .success: span?.finish(.succeeded)
                    case .failure(let error): span?.finish(.init(error))
                    }
                    continuation.resume(with: reply)
                }
                do {
                    if let deadline, deadline <= .now { throw Timeout() }
                    try node.launchInteraction(key: operationKey, withdraw: { answers.withdraw($0) }) { owner, work in
                        let context = Interaction(owner: owner, answers: answers, work: work)
                        await context.run(handler, deadline: deadline, deliver: deliver)
                    }
                } catch {
                    deliver(.failure(error))
                }
            }
        } onCancel: {
            answers.withdraw(CancellationReason.reader)
        }
    }
}
