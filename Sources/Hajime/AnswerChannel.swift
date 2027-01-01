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

import os

// Step progress needs to check outstanding requests with different answer types.
protocol AnswerStatus: AnyObject, Sendable {
    var isOpen: Bool { get }
}

/// One producer may answer before preparation returns. The execution consumes
/// exactly one result, after preparation succeeds or either side is withdrawn.
/// SDKs can answer on any executor. Never wake the consumer under the lock.
final class AnswerChannel<Answer: Sendable>: AnswerStatus {
    typealias Reply = Result<Answer, any Error>
    private enum State {
        case preparing(Reply?)
        case waiting
        case finished
    }
    private let state = OSAllocatedUnfairLock(initialState: State.preparing(nil))
    private let delivery = AsyncStream<Reply>.makeStream()

    var isOpen: Bool {
        state.withLock {
            switch $0 {
            case .preparing(nil), .waiting: true
            default: false
            }
        }
    }

    private enum Reservation { case buffered, deliver, rejected }

    @discardableResult func reserve(_ reply: Reply) -> Bool {
        let reservation = state.withLock { state -> Reservation in
            switch state {
            case .preparing(nil):
                state = .preparing(reply)
                return .buffered
            case .waiting:
                state = .finished
                return .deliver
            default:
                return .rejected
            }
        }
        if reservation == .deliver { delivery.continuation.yield(reply) }
        return reservation != .rejected
    }

    // Only the transition to waiting starts a request wait in step progress.
    @discardableResult func prepared() -> Bool {
        let (early, waiting) = state.withLock { state -> (Reply?, Bool) in
            guard case .preparing(let reply) = state else { return (nil, false) }
            state = reply == nil ? .waiting : .finished
            return (reply, reply == nil)
        }
        if let early { delivery.continuation.yield(early) }
        return waiting
    }

    func withdraw(_ error: any Error = CancellationReason.explicit) {
        // Release any buffered application value outside the lock.
        let prior = state.withLock { state in
            defer { state = .finished }
            return state
        }
        if case .finished = prior { return }
        delivery.continuation.yield(.failure(error))
    }

    func result() async -> Reply {
        defer { delivery.continuation.finish() }
        var reader = delivery.stream.makeAsyncIterator()
        return await reader.next() ?? .failure(CancellationReason.explicit)
    }
}
