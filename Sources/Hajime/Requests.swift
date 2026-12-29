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
    private let channel: RequestChannel<Input.Answer>

    fileprivate init(_ input: Input, _ channel: RequestChannel<Input.Answer>) {
        self.input = input
        self.channel = channel
    }

    deinit { channel.send(.failure(RequestError.abandoned)) }

    /// Reserve a result from any executor. Returns false for duplicate or withdrawn requests.
    @discardableResult public func finish(with result: Result<Input.Answer, any Error>) -> Bool {
        channel.send(result)
    }

    /// Reserve a successful void answer. The handler must still return successfully.
    @discardableResult public func finish() -> Bool where Input.Answer == Void {
        finish(with: .success(()))
    }

    /// Install one cleanup hook, joined before the caller resumes.
    public func onStop(_ cleanup: @escaping @isolated(any) @Sendable (Outcome) async -> Void) {
        channel.register { await cleanup($0) }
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

private final class RequestChannel<Answer: Sendable>: Sendable {
    typealias Reply = Result<Answer, any Error>
    enum Signal: Sendable {
        case answer(Reply)
        case returned
        case failed(any Error)
    }
    typealias Cleanup = @Sendable (Outcome) async -> Void
    let signals = AsyncStream<Signal>.makeStream()
    let owner: ExecutionOwner

    init(owner: ExecutionOwner) { self.owner = owner }

    private struct State {
        var accepted = false
        var closed: Outcome?
        var lateCleanup: Task<Void, Never>?
        var cleanup: Cleanup?
        var installed = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    @discardableResult func send(_ reply: Reply) -> Bool {
        let accepted = state.withLock {
            guard !$0.accepted, $0.closed == nil else { return false }
            $0.accepted = true
            return true
        }
        if accepted { signals.continuation.yield(.answer(reply)) }
        return accepted
    }

    var withdrawn: Bool { state.withLock { $0.accepted } }

    func withdraw() {
        state.withLock { $0.accepted = true }
    }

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

    var lateCleanup: Task<Void, Never>? { state.withLock { $0.lateCleanup } }

    func takeCleanup(_ outcome: Outcome) -> Cleanup? {
        state.withLock { current in
            current.closed = outcome
            let cleanup = current.cleanup
            current.cleanup = nil
            return cleanup
        }
    }

    func result() async -> Reply {
        var answer: Reply?
        var returned = false
        for await signal in signals.stream {
            switch signal {
            case .answer(let reply): answer = reply
            case .returned: returned = true
            case .failed(let error): return .failure(error)
            }
            if let answer, returned { return answer }
        }
        return .failure(CancellationReason.explicit)
    }
}

extension CycleNode {
    typealias Handler = @Sendable (any Sendable) async throws -> Void
    func handler(_ key: ObjectIdentifier) -> Handler? {
        requests[key] ?? parent?.handler(key)
    }
}

extension Execution {
    /// Delegate to the nearest capability. Timeout withdraws the interaction.
    public func request<R: Request>(_ input: R, timeout: Duration? = nil) async throws -> R.Answer {
        guard !node.closed else { throw CancellationReason.parentStopped }
        guard let handler = node.handler(ObjectIdentifier(R.self)) else { throw RequestError.unhandled }
        try Task.checkCancellation()
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        let span = node.timing.begin(.request(name: String(describing: R.self)))
        do {
            // Registration is immediate, but initiation must respect replacement.
            // A cancelled caller need not join the previous owner's teardown.
            if node.predecessor != nil, !node.closed {
                try await node.admission.wait(until: deadline)
            }
            if Task.isCancelled { throw CancellationReason.explicit }
            if let deadline, deadline <= .now { throw Timeout() }
        } catch {
            span?.finish(.init(error))
            throw error.operationError
        }
        let owner = ExecutionOwner.request(on: node.id)
        let channel = RequestChannel<R.Answer>(owner: owner)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                node.launch(
                    withdraw: channel.withdraw,
                    onRejection: {
                        span?.finish(.cancelled)
                        continuation.resume(
                            throwing: self.node.phase.outcome?.error ?? CancellationReason.parentStopped)
                    }
                ) {
                    let initiation = Task {
                        do {
                            try Task.checkCancellation()
                            try await owner.run {
                                if let deadline, deadline <= .now { throw Timeout() }
                                guard !channel.withdrawn else { throw CancellationReason.explicit }
                                try await handler(PendingRequest(input, channel))
                            }
                            channel.signals.continuation.yield(.returned)
                        } catch {
                            channel.withdraw()
                            channel.signals.continuation.yield(.failed(error))
                        }
                    }
                    let timer = deadline.map { limit in
                        Task {
                            try await Task.sleep(until: limit, clock: .continuous)
                            channel.withdraw()
                            channel.signals.continuation.yield(.failed(Timeout()))
                        }
                    }
                    var reply = await channel.result()
                    if Task.isCancelled {
                        reply = .failure(self.node.phase.outcome?.error ?? CancellationReason.explicit)
                    }
                    timer?.cancel()
                    let outcome: Outcome
                    switch reply {
                    case .success: outcome = .finished
                    case .failure(let error):
                        initiation.cancel()
                        if let reason = error.operationError as? CancellationReason {
                            outcome = .cancelled(reason)
                        } else {
                            outcome = .failed(Failure(error))
                        }
                    }
                    channel.signals.continuation.finish()
                    let cleanup = channel.takeCleanup(outcome)
                    let join = Task {
                        if let cleanup { await owner.run { await cleanup(outcome) } }
                        await initiation.value
                        await channel.lateCleanup?.value
                    }
                    await join.value
                    span?.finish(.init(outcome.error))
                    continuation.resume(with: reply)
                }
            }
        } onCancel: {
            channel.withdraw()
            channel.signals.continuation.yield(.failed(CancellationReason.explicit))
        }
    }
}
