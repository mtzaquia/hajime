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
        let payment = session.begin(Resumable<Int>("payment") {
            Step("present") { opened.resume() }
        }, policy: .replace)
        #expect(payment.name == "payment")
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
            error is AuthorizationError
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

    @Test("A forwarded cancellation belongs to the work, never to the next reader")
    func forwardedCancellation() async throws {
        let source = Resumable<Void>("source")
        let reader = Task { try await source.value }
        reader.cancel()
        let result = await reader.result
        guard case .failure(let error) = result,
              error as? CancellationReason == .reader else {
            Issue.record("Expected reader cancellation")
            return
        }
        #expect(source.state == .awaitingResume)
        source.resume()
        try await source.value

        let relay = Resumable<Void>("relay")
        relay.resume(with: result)
        #expect(relay.state == .cancelled(.explicit))
        for _ in 0..<2 {
            await #expect(throws: CancellationReason.explicit) { try await relay.value }
        }
        let initial = Resumable<Void>("initial") {
            Step("await-child") { try await reader.value }
        }
        await #expect(throws: CancellationReason.explicit) { try await initial.value }
        #expect(initial.state == .cancelled(.explicit))

        let work = Plan("work") {
            Step("await-child") { try await reader.value }
        }
        await #expect(throws: CancellationReason.explicit) { try await work.run() }
        let scope = Scope()
        await #expect(throws: CancellationReason.explicit) { try await scope.run(work) }
        await scope.cancel()

        let boot = Bootstrap { work }
        boot.start()
        await #expect(throws: CancellationReason.explicit) { try await boot.waitUntilReady() }
        #expect(boot.state == .cancelled)
        await boot.cancel()
        #expect(!Task.isCancelled)
    }

    @Test("Forwarding an owner's cancellation preserves its reason",
          arguments: [CancellationReason.explicit, .replaced, .scopeEnded])
    func forwardedOwnerCancellation(_ reason: CancellationReason) {
        let relay = Resumable<Void>("relay")
        relay.resume(throwing: reason)
        #expect(relay.state == .cancelled(reason))
    }

    @Test("Consumers can distinguish a cancelled reader, replacement and sign-out")
    func cancellationReason() async throws {
        let session = Scope()
        let first = session.begin(Resumable<Void>("authorize"), policy: .replace)
        let reader = Task { try await first.value }
        reader.cancel()
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        #expect(first.state == .awaitingResume)
        let second = session.begin(Resumable<Void>("authorize"), policy: .replace)
        await session.cancel()
        await first.cancel()
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await #expect(throws: CancellationReason.scopeEnded) { try await second.value }
        guard case .cancelled(let reason) = first.state else {
            Issue.record("Missing cancellation")
            return
        }
        #expect(reason == .replaced)
        #expect(first.state != second.state)
        await #expect(throws: CancellationReason.scopeEnded) { try await session.run("foreground", policy: .reuse) {} }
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
