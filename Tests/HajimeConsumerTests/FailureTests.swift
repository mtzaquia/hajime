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

private enum PaymentError: Error, Equatable { case declined, expired }

private struct Provider: Sendable {
    func authorize() async throws(PaymentError) { throw .declined }
    func capture(_ receipt: Int) async throws(PaymentError) { throw .expired }
}

@Suite("Execution outcomes through the public module", .timeLimit(.minutes(1)))
@MainActor
struct FailureTests {
    @Test("An application can retry startup after handling the original failure")
    func launchFailure() async {
        enum LaunchError: Error { case updateRequired, offline }
        for expected in [LaunchError.updateRequired, .offline, .updateRequired] {
            let app = Hajime.start("app") { _ in
                Step("restore") { throw expected }
            }
            await #expect(throws: expected) { try await app.ready() }
            await app.stop()
        }
    }

    @Test("A callback failure keeps its identity through nested execution and replay")
    func originalFailure() async throws {
        final class Problem: Error {}
        let original = Problem()
        let session = Hajime.start("app")
        let receipt = session.spawn(.ephemeral("paid", Int.self), events: { .on(Int.self) { _ in .finish { throw original } } })
        let capture = Plan { Step("finish") { _ = try await receipt.value } }
        let payment = Plan("checkout") { Step("capture") { try await capture.run() } }
        session.send(42)
        let boot = session.spawn(.resident("services")) { _ in payment }
        await #expect { try await receipt.value } throws: { ($0 as? Problem) === original }
        await #expect { try await payment.run() } throws: { ($0 as? Problem) === original }
        await #expect { try await session.submit(payment).value } throws: { ($0 as? Problem) === original }
        for _ in 0..<2 {
            await #expect { try await boot.ready() } throws: { ($0 as? Problem) === original }
        }
        guard case .failed(let failure) = boot.state else {
            Issue.record("Expected a failed startup")
            return
        }
        #expect((failure.error as? Problem) === original)
        await session.stop()
    }
    @Test("Hajime recognizes Swift cancellation and every cancellation reason")
    func cancellation() {
        #expect(Hajime.isCancellation(CancellationError()))
        for reason in [CancellationReason.reader, .explicit, .replaced, .scopeEnded] {
            #expect(Hajime.isCancellation(reason))
        }
        #expect(!Hajime.isCancellation(PaymentError.declined))
    }

    @Test("A submitted plan preserves the domain through composition and function references")
    func composition() async throws {
        let session = Hajime.start("app")
        let provider = Provider()
        let log = Step("log") {}
        let prepare = Plan { log }
        let charge = Plan {
            prepare
            Parallel {
                log
                Step("authorize", provider.authorize).when { true }
            }
        }
        let includeCharge = true
        let plan = Plan("payment") {
            if includeCharge { charge } else { log }
            for _ in 0..<2 { log }
        }
        await #expect(throws: PaymentError.declined) { try await session.submit(plan, policy: .reuse).value }
        await session.stop()
    }

    @Test("An initial failure overrides buffered input and continuation failures replay")
    func phases() async {
        let provider = Provider()
        let app = Hajime.start("app")
        let initial = app.spawn(.ephemeral("initial")) { _ in
            Step("authorize", provider.authorize)
        } events: { .on(Int.self) { input in .finish { try await provider.capture(input) } } }
        app.send(1)
        await #expect(throws: PaymentError.declined) { try await initial.value }
        let payment = app.spawn(.ephemeral("payment")) { _ in
            Step("present") {}
        } events: { .on(Int.self) { input in .finish { try await provider.capture(input) } } }
        app.send(1)
        app.send(2)
        for _ in 0..<2 {
            await #expect(throws: PaymentError.expired) { try await payment.value }
        }
        let recovered = app.spawn(.ephemeral("recovery"), events: {
            .on(Int.self) { _ in
                .finish { try await provider.authorize() }
            }
        })
        app.send(2)
        await #expect(throws: PaymentError.declined) { try await recovered.value }
        await app.stop()
    }

    @Test("Inline replacement matches a named plan and joins its cleanup")
    func planIdentity() async throws {
        let session = Hajime.start("session")
        let started = Gate()
        let hold = Gate()
        var returned = false
        let payment = Plan("payment") {
            Step("present") { @MainActor in
                started.open()
                await hold.wait()
                returned = true
            }
        }
        let first = session.submit(payment, policy: .reuse)
        await started.wait()
        try await session.submit("payment", policy: .replace) {}.value
        #expect(returned)
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await session.stop()
    }

    @Test("A callback with a typed result can settle a reused operation")
    func callbackIdentity() async throws {
        let app = Hajime.start("app")
        let first = app.spawn(.ephemeral("payment"), policy: .reuse, events: {
            .on(Result<Int, PaymentError>.self) { result in
                .finish { try result.get() }
            }
        })
        let reused = app.spawn(.ephemeral("payment"), policy: .reuse, events: { .on(Result<Int, PaymentError>.self) { _ in .finish { 0 } } })
        #expect(first === reused)
        app.send(Result<Int, PaymentError>.failure(.declined))
        await #expect(throws: PaymentError.declined) { _ = try await first.value }
        await app.stop()
    }

    @Test("Events retain the owning cycle's reason when embedded in a plan")
    func eventCancellation() async throws {
        let app = Hajime.start("app")
        let unlock = app.spawn(.ephemeral("unlock"), events: { .on(Int.self) { _ in .finish {} } })
        let reader = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await unlock.value
        }
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        #expect(!unlock.state.isTerminal)
        await app.stop()
        let plan = Plan { unlock.wait }
        await #expect(throws: CancellationReason.scopeEnded) { try await plan.run() }
    }

    @Test("A nested event keeps the original domain error in failure and progress")
    func nestedEvent() async throws {
        let app = Hajime.start("app")
        let approval = app.spawn(.ephemeral("approval", Void.self), events: {
            .on(Int.self) { _ in
                .finish { throw PaymentError.declined }
            }
        })
        app.send(1)
        let boot = app.spawn(.resident("session")) { _ in
            Plan { approval.wait }
            Step("unreached") { Issue.record("Should stop") }
        }
        await #expect(throws: PaymentError.declined) { try await boot.ready() }
        var progress = boot.progress.makeAsyncIterator()
        let step = try #require(await progress.next())
        guard case .failed(let failure) = step.phase else {
            Issue.record("Missing failure")
            return
        }
        #expect(failure.error as? PaymentError == .declined)
        #expect(failure.errorType == "PaymentError")
        await app.stop()
    }
}
