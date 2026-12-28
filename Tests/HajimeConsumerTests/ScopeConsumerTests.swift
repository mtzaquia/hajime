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
@MainActor
struct ScopeConsumerTests {
    @Test("Beginning a payment starts presentation without a reader")
    func payment() async throws {
        let session = Hajime.start("session")
        let opened = Gate()
        let payment = session.spawn(.ephemeral("payment"), policy: .replace) { _ in
            Step("present") { opened.open() }
        } events: { .on(Int.self) { code in .finish { code } } }
        #expect(payment.name == "payment")
        await opened.wait()
        #expect(!payment.state.isTerminal)
        session.send(7)
        #expect(try await payment.value == 7)
        #expect(payment.state.isTerminal)
        await session.stop()
        #expect(try await payment.value == 7)
    }

    @Test("A typed callback settles the selected shared attempt and a retry is fresh")
    func authorization() async throws {
        let session = Hajime.start("session")
        func begin() -> Hajime.Ephemeral<Int> {
            session.spawn(.ephemeral("authorization"), policy: .reuse, events: {
                .on(Result<Int, AuthorizationError>.self) { response in
                    .finish { try response.get() }
                }
            })
        }
        let first = begin()
        #expect(first === begin())
        session.send(Result<Int, AuthorizationError>.failure(.denied))
        await #expect(throws: AuthorizationError.denied) { _ = try await first.value }
        #expect(first.state.isTerminal)
        let retry = begin()
        #expect(retry !== first)
        session.send(Result<Int, AuthorizationError>.success(2))
        #expect(try await retry.value == 2)
        await session.stop()
    }

    @Test("Launch restores the session before choosing how to initialize")
    func launch() async throws {
        let lifecycle = Hajime.start("app")
        var restored = false
        var signedIn = false
        let launch = Plan("launch") {
            Step("restore") { @MainActor in restored = true }
            Step("sign-in") { @MainActor in signedIn = true }.when { @MainActor in !restored }
        }
        try await lifecycle.submit(launch, policy: .reuse).value
        let services = lifecycle.spawn(.resident("services"))
        #expect(restored && !signedIn && services.isReady)
        await lifecycle.stop()
        #expect(!services.isReady)
    }

    @Test("Forwarded reader cancellation becomes explicit cancellation")
    func forwardedCancellation() async throws {
        let app = Hajime.start("app")
        let source = app.spawn(.ephemeral("source"), events: { .on(Int.self) { _ in .finish {} } })
        let reader = Task { try await source.value }
        reader.cancel()
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        app.send(1)
        try await source.value
        let relay = app.spawn(.ephemeral("relay"), events: {
            .on(Int.self) { _ in
                .finish { try await reader.value }
            }
        })
        app.send(2)
        for _ in 0..<2 {
            await #expect(throws: CancellationReason.explicit) { try await relay.value }
        }
        #expect(relay.state == .cancelled(.explicit))
        let work = Plan("work") { Step("wait") { try await reader.value } }
        await #expect(throws: CancellationReason.explicit) { try await work.run() }
        await #expect(throws: CancellationReason.explicit) { try await app.submit(work).value }
        let boot = app.spawn(.resident("boot")) { _ in work }
        await #expect(throws: CancellationReason.explicit) { try await boot.ready() }
        #expect(!Task.isCancelled)
        await app.stop()
    }

    @Test("Forwarding an owner's cancellation preserves its reason",
          arguments: [CancellationReason.explicit, .replaced, .scopeEnded])
    func forwardedOwnerCancellation(_ reason: CancellationReason) async {
        let app = Hajime.start("app")
        let relay = app.spawn(.ephemeral("relay", Void.self), events: { .on(Int.self) { _ in .finish { throw reason } } })
        app.send(1)
        await #expect(throws: reason) { try await relay.value }
        #expect(relay.state == .cancelled(reason))
        await app.stop()
    }

    @Test("Consumers can distinguish a cancelled reader, replacement and sign-out")
    func cancellationReason() async throws {
        let session = Hajime.start("session")
        let first = session.spawn(.ephemeral("authorize"), policy: .replace, events: { .on(Int.self) { _ in .finish {} } })
        let reader = Task { try await first.value }
        reader.cancel()
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        #expect(first.isReady)
        let second = session.spawn(.ephemeral("authorize"), policy: .replace, events: { .on(Int.self) { _ in .finish {} } })
        await session.stop()
        await first.stop()
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await #expect(throws: CancellationReason.scopeEnded) { try await second.value }
        #expect(first.state == .cancelled(.replaced))
        #expect(first.state != second.state)
        await #expect(throws: CancellationReason.scopeEnded) { try await session.submit("refresh", policy: .reuse) {}.value }
    }

    @Test("An app-owned approval survives replacing a session")
    func sessionLifetime() async throws {
        let app = Hajime.start("app")
        let approval = app.spawn(.ephemeral("approval"), events: { .on(Int.self) { _ in .finish {} } })
        for _ in 0..<2 {
            let session = app.spawn(.resident("session"), policy: .replace) { _ in Background { approval.wait } }
            try await session.ready()
        }
        #expect(!approval.state.isTerminal)
        await app.stop()
        #expect(approval.state == .cancelled(.scopeEnded))
    }
}
