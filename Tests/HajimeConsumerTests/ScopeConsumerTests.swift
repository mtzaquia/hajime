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

import Hajime
import Testing

private enum AuthorizationError: Error { case denied }

@Suite("Scoped operations through the public module", .timeLimit(.minutes(1)))
struct ScopeConsumerTests {
    @Test("Beginning a payment starts presentation without a reader")
    func payment() async throws {
        let session = Scope()
        let opened = Resumable<Void>("opened")
        let payment = Resumable<Int>("payment") {
            Step("present") { opened.resume() }
        }
        #expect(payment.name == "payment")
        session.begin(payment, policy: .replace)
        try await opened.value
        #expect(!payment.state.isTerminal)
        payment.resume(with: .success(7))
        #expect(try await payment.value == 7)
        #expect(payment.state.isTerminal)
        await session.cancel()
        #expect(try await payment.value == 7)
    }

    @Test("A typed callback settles the selected shared attempt and a retry is fresh")
    func authorization() async throws {
        let session = Scope()
        let first = session.begin(Resumable<Int>("authorization"), policy: .reuse)
        let shared = session.begin(Resumable<Int>("authorization"), policy: .reuse)
        #expect(first === shared)
        let callback: @Sendable (Result<Int, AuthorizationError>) -> Void = shared.resume(with:)
        callback(.failure(.denied))
        #expect(first.state.isTerminal)
        await #expect {
            try await first.value
        } throws: { error in
            guard case .failed(is AuthorizationError) = error as? ExecutionError<any Error> else { return false }
            return true
        }

        let retry = session.begin(Resumable<Int>("authorization"), policy: .reuse)
        #expect(retry !== first)
        callback(.success(1))
        #expect(!retry.state.isTerminal)
        retry.resume(with: .success(2))
        #expect(try await retry.value == 2)
        await session.cancel()
    }

    @Test("A launch can restore the session before choosing how to initialize")
    @MainActor
    func launch() async throws {
        let lifecycle = Scope()
        let boot = Bootstrap("services") {}
        var restored = false
        var signedIn = false
        let restore = Plan {
            Step("restore") { @MainActor in restored = true }
        }
        let launch = Plan("launch") {
            restore
            Step("sign-in") { @MainActor in signedIn = true }
                .when { @MainActor in !restored }
            Step("boot") {
                boot.start()
                try await boot.waitUntilReady()
            }
        }
        #expect(launch.name == "launch")
        #expect(boot.name == "services")
        try await lifecycle.run(launch, policy: .reuse)
        #expect(restored)
        #expect(!signedIn)
        #expect(boot.isReady)
        await lifecycle.cancel()
        #expect(boot.isReady)
        await boot.cancel()
    }

    @Test("Consumers can distinguish a cancelled reader, replacement and sign-out")
    func cancellationReason() async throws {
        let session = Scope()
        let first = session.begin(Resumable<Void>("authorize"), policy: .replace)
        let reader = Task { try await first.value }
        reader.cancel()
        await #expect {
            try await reader.value
        } throws: { error in
            guard case .cancelled(.reader) = error as? ExecutionError<any Error> else { return false }
            return true
        }
        #expect(first.state == .awaitingResume)
        let second = session.begin(Resumable<Void>("authorize"), policy: .replace)
        await session.cancel()
        await first.cancel()
        await #expect {
            try await first.value
        } throws: { error in
            guard case .cancelled(.replaced) = error as? ExecutionError<any Error> else { return false }
            return true
        }
        await #expect {
            try await second.value
        } throws: { error in
            guard case .cancelled(.scopeEnded) = error as? ExecutionError<any Error> else { return false }
            return true
        }
        guard case .cancelled(let reason) = first.state else {
            Issue.record("Missing cancellation")
            return
        }
        #expect(reason == .replaced)
        #expect(first.state != second.state)
        await #expect {
            try await session.run("foreground", policy: .reuse) {}
        } throws: { error in
            guard case .cancelled(.scopeEnded) = error as? ExecutionError<any Error> else { return false }
            return true
        }
    }

    @Test("An independent operation belongs to the session across bootstrap restarts")
    func sessionLifetime() async throws {
        let session = Scope()
        let approval = session.begin(Resumable<Void>("approval"))
        let boot = Bootstrap { Background { approval } }
        boot.start()
        try await boot.waitUntilReady()
        boot.start()
        try await boot.waitUntilReady()
        await boot.cancel()
        #expect(!approval.state.isTerminal)
        await session.cancel()
        #expect(approval.state == .cancelled(.scopeEnded))
        #expect(approval.state.isTerminal)
    }
}
