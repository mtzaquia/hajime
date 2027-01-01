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
    ///
    /// After setup, an accepted answer immediately stops counting toward the
    /// calling step's ``StepProgress/Phase/waiting`` phase. Cleanup remains asynchronous.
    @discardableResult public func finish(with result: Result<Input.Answer, any Error>) -> Bool {
        context.answers.reserve(result)
    }

    /// Reserve a successful void answer. The handler must still return successfully.
    @discardableResult public func finish() -> Bool where Input.Answer == Void {
        finish(with: .success(()))
    }

    /// Install one cleanup hook, joined before the caller resumes.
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
    let answers = AnswerChannel<Input.Answer>()
    typealias Cleanup = @Sendable (Outcome) async -> Void
    let owner: ExecutionOwner

    init(owner: ExecutionOwner) { self.owner = owner }

    // Setup can still be presenting a sheet when cancellation arrives. The
    // second side to arrive runs cleanup, always outside the lock.
    private enum Hook {
        case open
        case registered(Cleanup)
        case stopping(Outcome)
        case consumed(Task<Void, Never>?)
    }
    private let hook = OSAllocatedUnfairLock(initialState: Hook.open)

    func register(_ cleanup: @escaping Cleanup) {
        let late: Outcome? = hook.withLock { state in
            switch state {
            case .open:
                state = .registered(cleanup)
                return nil
            case .stopping(let outcome):
                state = .consumed(nil)
                return outcome
            default: preconditionFailure("Only one request cleanup is allowed")
            }
        }
        if let late {
            let task = Task { [owner] in await owner.run { await cleanup(late) } }
            hook.withLock { $0 = .consumed(task) }
        }
    }

    @MainActor private func stop(with outcome: Outcome, joining setup: Task<Void, Never>) async {
        let cleanup: Cleanup? = hook.withLock { state in
            if case .registered(let cleanup) = state {
                state = .consumed(nil)
                return cleanup
            }
            state = .stopping(outcome)
            return nil
        }
        if let cleanup { await owner.run { await cleanup(outcome) } }
        await setup.value
        // Joining setup guarantees that any late registration has returned.
        if case .consumed(let task) = hook.withLock({ $0 }) { await task?.value }
    }

    @MainActor func run(
        _ input: Input, handler: @escaping CycleNode.Handler, on node: CycleNode,
        deadline: ContinuousClock.Instant?, step: ExecutionOwner.Step?
    ) async -> Result<Input.Answer, any Error> {
        let setup = Task { [self] in
            do {
                try await node.waitForAdmission()
                try await owner.run { [self] in
                    guard answers.isOpen else { return }
                    if let deadline, deadline <= .now { throw Timeout() }
                    try await handler(PendingRequest(input, self))
                }
                if answers.prepared(), let step {
                    step.progress?.beginWaiting(step.id, for: answers)
                }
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
        if let step { step.progress?.endWaiting(step.id, for: answers) }
        timer?.cancel()
        let outcome: Outcome
        switch reply {
        case .success: outcome = .finished
        case .failure(let error):
            setup.cancel()
            outcome = Outcome(failure: error)
        }

        await stop(with: outcome, joining: setup)
        return reply
    }
}

extension CycleNode {
    typealias Handler = @Sendable (any Sendable) async throws -> Void
    func handler(_ key: ObjectIdentifier) -> Handler? {
        requests[key] ?? parent?.handler(key)
    }
}

extension Execution {
    /// Ask the nearest registered handler on this execution or an ancestor.
    ///
    /// Call a local service directly when the feature already owns it. A request
    /// delegates to a provider and throws `RequestError.unhandled` if none exists.
    /// A step reports ``StepProgress/Phase/waiting`` if setup returns with an
    /// outstanding request. The wait ends before request cleanup runs.
    /// Cancelling the caller withdraws the pending request and joins cleanup.
    public func request<R: Request>(_ input: R, timeout: Duration? = nil) async throws -> R.Answer {
        guard !node.closed else { throw CancellationReason.parentStopped }
        guard let handler = node.handler(ObjectIdentifier(R.self)) else { throw RequestError.unhandled }
        if Task.isCancelled { throw CancellationReason.reader }
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        let span = node.timing.begin(.request(name: String(describing: R.self)))
        // A timing observer may have synchronously replaced the requester.
        guard !node.closed else {
            let error = node.phase.outcome?.error ?? CancellationReason.parentStopped
            span?.finish(.init(error))
            throw error
        }
        let (owner, step) = ExecutionOwner.request(on: node.id)
        let context = RequestContext<R>(owner: owner)
        return try await withTaskCancellationHandler {
            let task = node.launchRequest(withdraw: { context.answers.withdraw($0) }) { [node] in
                let reply = await context.run(input, handler: handler, on: node, deadline: deadline, step: step)
                switch reply {
                case .success: span?.finish(.succeeded)
                case .failure(let error): span?.finish(.init(error))
                }
                return reply
            }
            return try await task.value.get()
        } onCancel: {
            context.answers.withdraw(CancellationReason.reader)
        }
    }
}
