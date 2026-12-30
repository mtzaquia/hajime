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

/// An application capability with a single typed answer.
public protocol Request: Sendable {
    associatedtype Answer: Sendable = Void
}

/// No handler was registered, or a handler released its last responder without answering.
public enum RequestError: Error, Equatable { case unhandled, abandoned }

/// A responder can escape to an SDK callback. Only the first answer is accepted.
public final class PendingRequest<Input: Request>: Sendable {
    /// The value supplied by the requesting operation.
    public let input: Input
    private let context: RequestContext<Input>

    fileprivate init(_ input: Input, _ context: RequestContext<Input>) {
        self.input = input
        self.context = context
    }

    deinit { context.answers.reserve(.failure(RequestError.abandoned)) }

    /// Reserve a result from any executor. Returns false for duplicate or withdrawn requests.
    @discardableResult public func finish(with result: Result<Input.Answer, any Error>) -> Bool {
        context.answers.reserve(result)
    }

    /// Reserve a successful void answer. The handler must still return successfully.
    @discardableResult public func finish() -> Bool where Input.Answer == Void {
        finish(with: .success(()))
    }

    /// Register one cleanup during initiation. The caller waits for it on every outcome.
    /// On cancellation it can run concurrently with the rest of the handler.
    public func onStop(_ cleanup: @escaping @isolated(any) @Sendable (Outcome) async -> Void) {
        context.register { await cleanup($0) }
    }
}

/// Nearest registration wins, even during startup.
public struct RequestHandlers<C: Cycle>: Sendable {
    var entries: [ObjectIdentifier: @Sendable (Execution<C>, any Sendable) async throws -> Void] = [:]

    /// Start a chain. Resolve each request at its nearest registered provider.
    public static func handle<R: Request>(
        _ type: R.Type,
        _ body: @escaping @isolated(any) @Sendable (Execution<C>, PendingRequest<R>) async throws -> Void
    ) -> Self { Self().handle(type, body) }

    /// Start a chain. Resolve each request at its nearest registered provider.
    public static func handle<R: Request>(
        _ type: R.Type, _ body: @escaping @isolated(any) @Sendable (PendingRequest<R>) async throws -> Void
    ) -> Self { Self().handle(type, body) }

    /// Append a distinct request type. A second registration of the same type is invalid.
    public func handle<R: Request>(
        _ type: R.Type, _ body: @escaping @isolated(any) @Sendable (PendingRequest<R>) async throws -> Void
    ) -> Self { handle(type) { _, request in try await body(request) } }

    /// Append a distinct request type. A second registration of the same type is invalid.
    public func handle<R: Request>(
        _ type: R.Type,
        _ body: @escaping @isolated(any) @Sendable (Execution<C>, PendingRequest<R>) async throws -> Void
    ) -> Self {
        var copy = self
        let key = ObjectIdentifier(type)
        precondition(entries[key] == nil, "Duplicate request registration")
        copy.entries[key] = { owner, pending in try await body(owner, pending as! PendingRequest<R>) }
        return copy
    }
}

private final class RequestContext<Input: Request>: Sendable {
    let answers: AnswerChannel<Input.Answer>
    typealias Handler = @Sendable (PendingRequest<Input>) async throws -> Void
    typealias Cleanup = @Sendable (Outcome) async -> Void
    let owner: ExecutionOwner

    init(owner: ExecutionOwner, answers: AnswerChannel<Input.Answer>) {
        self.owner = owner
        self.answers = answers
    }

    private struct State {
        var closed: Outcome?
        var lateCleanup: Task<Void, Never>?
        var cleanup: Cleanup?
        var installed = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func register(_ cleanup: @escaping Cleanup) {
        let late: Outcome? = state.withLock {
            precondition(!$0.installed, "Only one request cleanup is allowed")
            $0.installed = true
            if $0.closed == nil { $0.cleanup = cleanup }
            return $0.closed
        }
        // Cancellation may interrupt presentation before the handler has
        // registered its cleanup. Start it promptly, then join after initiation.
        if let late {
            let task = Task { [owner] in await owner.run { await cleanup(late) } }
            state.withLock { $0.lateCleanup = task }
        }
    }

    private var lateCleanup: Task<Void, Never>? { state.withLock { $0.lateCleanup } }

    private func takeCleanup(_ outcome: Outcome) -> Cleanup? {
        state.withLock { current in
            current.closed = outcome
            let cleanup = current.cleanup
            current.cleanup = nil
            return cleanup
        }
    }

    @MainActor private var started = false

    @MainActor func run(
        _ input: Input, handler: @escaping Handler,
        after predecessor: Task<Void, Never>?, deadline: ContinuousClock.Instant?,
        deliver: (Result<Input.Answer, any Error>) -> Void
    ) async {
        let initiation = Task { [self] in
            await predecessor?.value
            guard answers.isOpen else { return }
            if let deadline, deadline <= .now {
                answers.withdraw(Timeout())
                return
            }
            started = true
            do {
                try await owner.run { [self] in
                    guard answers.isOpen else { return }
                    try await handler(PendingRequest(input, self))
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
        if !started {
            // No provider to clean up. Release this caller now, but keep the
            // predecessor in the chain for the next replacement and owner stop.
            deliver(reply)
            await initiation.value
            return
        }

        let outcome: Outcome
        switch reply {
        case .success: outcome = .finished
        case .failure(let error):
            initiation.cancel()
            outcome = Outcome(failure: error)
        }
        // Dismissal can be what lets initiation return. Join both paths,
        // including a hook installed while initiation was being cancelled.
        if let cleanup = takeCleanup(outcome) {
            await owner.run { await cleanup(outcome) }
        }
        await initiation.value
        await lateCleanup?.value
        deliver(reply)
    }
}

extension CycleNode {
    typealias Handler = @Sendable (any Sendable) async throws -> Void
    func handler(_ key: ObjectIdentifier) -> Handler? {
        requests[key] ?? parent?.handler(key)
    }

    // The job starts immediately so it can observe withdrawal during the wait.
    // Only the provider waits for predecessor cleanup before starting.
    fileprivate func launchRequest(
        key: Key?, withdraw: @escaping @Sendable (any Error) -> Void,
        run: @escaping @MainActor (ExecutionOwner, Task<Void, Never>?) async -> Void
    ) throws {
        guard !closed else { throw phase.outcome?.error ?? CancellationReason.parentStopped }
        if Task.isCancelled { throw CancellationReason.reader }

        // A slot survives rapid replacements. Each invocation gets its own job.
        let previous = key.flatMap { keyedRequests[$0] }
        let slot = key.map { _ in previous?.slot ?? UUID() }
        let owner = try ExecutionOwner.request(on: id, slot: slot)
        let prior = previous.flatMap { jobs[$0.job] }
        let predecessor = prior?.task ?? self.predecessor
        let token = UUID()
        let task = Task {
            await run(owner, predecessor)
            jobs[token] = nil
            if let key, keyedRequests[key]?.job == token { keyedRequests[key] = nil }
        }
        jobs[token] = Job(task: task, withdraw: withdraw)
        if let key, let slot { keyedRequests[key] = (slot, token) }
        prior?.withdraw?(CancellationReason.replaced)
    }
}

extension Execution {
    /// Ask the nearest registered handler on this execution or an ancestor.
    /// Cancelling the caller withdraws this request and joins its cleanup.
    public func request<R: Request>(_ input: R, timeout: Duration? = nil) async throws -> R.Answer {
        guard !node.closed else { throw CancellationReason.parentStopped }
        guard let handler = node.handler(ObjectIdentifier(R.self)) else { throw RequestError.unhandled }
        return try await performRequest(input, key: nil, timeout: timeout) { try await handler($0) }
    }

    /// Handle one request locally, without looking up or installing a provider.
    ///
    /// Calls are independent by default. A key replaces the previous caller-handled
    /// request of the same type and key on this execution. The new handler waits
    /// for the previous handler and its cleanup. Timeout includes that wait.
    ///
    /// The first withdrawal the request accepts wins. Caller cancellation reports
    /// `.reader` once accepted, even if the owner subsequently stops. Register
    /// `pending.onStop` during initiation to finish cleanup before this call returns.
    public func request<R: Request>(
        _ input: R, key: (any Hashable & Sendable)? = nil, timeout: Duration? = nil,
        _ handler: @escaping @isolated(any) @Sendable (PendingRequest<R>) async throws -> Void
    ) async throws -> R.Answer {
        try await performRequest(input, key: key.map { Key(R.self, $0) }, timeout: timeout) { pending in
            try await handler(pending)
        }
    }

    private func performRequest<R: Request>(
        _ input: R, key: Key?, timeout: Duration?, handler: @escaping RequestContext<R>.Handler
    ) async throws -> R.Answer {
        guard !node.closed else { throw CancellationReason.parentStopped }
        if Task.isCancelled { throw CancellationReason.reader }
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        let span = node.timing.begin(.request(name: String(describing: R.self)))
        let answers = AnswerChannel<R.Answer>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let deliver: @MainActor (Result<R.Answer, any Error>) -> Void = { reply in
                    switch reply {
                    case .success: span?.finish(.succeeded)
                    case .failure(let error): span?.finish(.init(error))
                    }
                    continuation.resume(with: reply)
                }
                do {
                    if let deadline, deadline <= .now { throw Timeout() }
                    try node.launchRequest(key: key, withdraw: { answers.withdraw($0) }) { owner, previous in
                        let context = RequestContext<R>(owner: owner, answers: answers)
                        await context.run(input, handler: handler, after: previous, deadline: deadline, deliver: deliver)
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
