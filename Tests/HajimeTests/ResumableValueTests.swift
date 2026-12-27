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

import Testing
@testable import Hajime

private enum CallbackFailure: Error {
    case expected
}

private enum DuplicateCallbackFailure: Error {
    case ignored
}

@Suite("Shared callback values")
struct ResumableValueTests {
    @Test("Success is buffered before the first waiter")
    func buffersEarlySuccess() async throws {
        let event = Resumable<Int>("remote-configuration")

        event.resume(returning: 42)

        #expect(try await event.value == 42)
        #expect(try await event.value == 42)
    }

    @Test("A late success resumes its waiter")
    func deliversLateSuccess() async throws {
        let event = Resumable<String>("push-registration")
        let waiter = Task {
            try await event.value
        }
        try await waitForWaiters(1, on: event)

        event.resume(returning: "registered")

        #expect(try await waiter.value == "registered")
    }

    @Test("Failure is buffered before the first waiter")
    func buffersEarlyFailure() async throws {
        let event = Resumable<Int>("remote-configuration")

        event.resume(throwing: CallbackFailure.expected)

        await expectExecutionError(.failed(CallbackFailure.self)) {
            try await event.value
        }
        await expectExecutionError(.failed(CallbackFailure.self)) {
            try await event.value
        }
    }

    @Test("A late failure resumes its waiter")
    func deliversLateFailure() async throws {
        let event = Resumable<Int>("push-registration")
        let waiter = Task {
            try await event.value
        }
        try await waitForWaiters(1, on: event)

        event.resume(throwing: CallbackFailure.expected)

        await expectExecutionError(.failed(CallbackFailure.self)) {
            try await waiter.value
        }
    }

    @Test("Concurrent waiters receive the same result")
    func resumesMultipleWaiters() async throws {
        let event = Resumable<Int>("account-restoration")
        let waiters = (0..<20).map { _ in
            Task {
                try await event.value
            }
        }
        try await waitForWaiters(waiters.count, on: event)

        event.resume(returning: 7)

        for waiter in waiters {
            #expect(try await waiter.value == 7)
        }
    }

    @Test("Cancelling one waiter leaves the operation and other waiters intact")
    func isolatesWaiterCancellation() async throws {
        let event = Resumable<Int>("account-restoration")
        let cancelledWaiter = Task {
            try await event.value
        }
        let survivingWaiter = Task {
            try await event.value
        }
        try await waitForWaiters(2, on: event)

        cancelledWaiter.cancel()

        await expectExecutionError(.cancelled(.reader)) {
            try await cancelledWaiter.value
        }
        try await waitForWaiters(1, on: event)

        event.resume(returning: 9)

        #expect(try await survivingWaiter.value == 9)
        #expect(try await event.value == 9)
    }

    @Test("The first success wins over duplicate resolutions")
    func keepsFirstSuccessfulResolution() async throws {
        let event = Resumable<Int>("push-registration")

        event.resume(returning: 1)
        event.resume(returning: 2)
        event.resume(throwing: DuplicateCallbackFailure.ignored)

        #expect(try await event.value == 1)
    }

    @Test("The first failure wins over duplicate resolutions")
    func keepsFirstFailedResolution() async throws {
        let event = Resumable<Int>("push-registration")

        event.resume(throwing: CallbackFailure.expected)
        event.resume(returning: 2)
        event.resume(throwing: DuplicateCallbackFailure.ignored)

        await expectExecutionError(.failed(CallbackFailure.self)) {
            try await event.value
        }
    }

    @Test("Void callbacks provide a value-free success convenience")
    func succeedsWithoutValue() async throws {
        let event = Resumable<Void>("migration-finished")

        event.resume()

        try await event.value
    }

    @Test("Concurrent synchronous resolutions are safe and first-wins")
    func resolvesConcurrently() async throws {
        let event = Resumable<Int>("delegate-race")

        await withTaskGroup(of: Void.self) { group in
            for value in 0..<100 {
                group.addTask {
                    event.resume(returning: value)
                }
            }
        }

        #expect((0..<100).contains(try await event.value))
    }

    @Test("Synchronous fulfillment is callable from the main actor")
    @MainActor
    func fulfillsFromMainActor() async throws {
        let event = Resumable<Int>("delegate-callback")

        event.resume(returning: 23)

        #expect(try await event.value == 23)
    }

    private func waitForWaiters<Value: Sendable>(
        _ count: Int,
        on event: Resumable<Value>
    ) async throws {
        let deadline = TestDeadline("event.pendingWaiterCount != count")
        while event.pendingWaiterCount != count {
            try deadline.check()
            await Task.yield()
        }
    }
}
