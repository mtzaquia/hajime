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
struct FailureTests {
    @Test("An app handler receives the current launch failure after every restart")
    @MainActor
    func launchFailure() async {
        enum LaunchError: Error { case updateRequired, offline }
        var problem = LaunchError.updateRequired
        let boot = Bootstrap {
            Step("restore") { @MainActor in throw problem }
        }

        for expected in [LaunchError.updateRequired, .offline, .updateRequired] {
            problem = expected
            boot.start()
            let presented = await Task { () -> LaunchError? in
                do {
                    try await boot.waitUntilReady()
                    return nil
                } catch {
                    return error as? LaunchError
                }
            }.value
            #expect(presented == expected)
        }
        await boot.cancel()
    }

    @Test("A callback failure keeps its identity through nested execution and replay")
    func originalFailure() async throws {
        final class Problem: Error {}
        let original = Problem()
        let receipt = Resumable<Int>("paid")
        let capture = Plan { Step("finish") { _ = try await receipt.value } }
        let payment = Plan("checkout") { Step("capture") { try await capture.run() } }
        receipt.resume(throwing: original)
        let session = Scope()
        let boot = Bootstrap { payment }
        boot.start()
        await #expect { try await receipt.value } throws: { ($0 as? Problem) === original }
        await #expect { try await payment.run() } throws: { ($0 as? Problem) === original }
        await #expect { try await session.run(payment) } throws: { ($0 as? Problem) === original }
        for _ in 0..<2 {
            await #expect { try await boot.waitUntilReady() } throws: { ($0 as? Problem) === original }
        }
        guard case .failed(let failure) = boot.state else {
            Issue.record("Expected a failed bootstrap")
            return
        }
        #expect((failure.error as? Problem) === original)
        await boot.cancel()
        await session.cancel()
    }

    @Test("Hajime recognizes Swift cancellation and every cancellation reason")
    func cancellation() {
        #expect(Hajime.isCancellation(CancellationError()))
        for reason in [CancellationReason.reader, .explicit, .replaced, .scopeEnded] {
            #expect(Hajime.isCancellation(reason))
        }
        #expect(!Hajime.isCancellation(PaymentError.declined))
    }

    @Test("A scoped plan preserves the domain through composition and function references")
    func composition() async throws {
        let session = Scope()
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
        await #expect(throws: PaymentError.declined) { try await session.run(plan, policy: .reuse) }
        await session.cancel()
    }

    @Test("An initial failure overrides buffered input and continuation failures replay")
    func phases() async {
        let provider = Provider()
        let initial = Resumable<Int>("initial") {
            Step("authorize", provider.authorize)
        }
        initial.resume(throwing: PaymentError.expired)
        await #expect(throws: PaymentError.declined) { try await initial.value }
        let payment = Resumable<Int>("payment") {
            Step("present") {}
        } resume: { receipt in
            Step("capture") {
                try await provider.capture(receipt)
            }
        }
        payment.resume(with: .success(1))
        payment.resume(throwing: PaymentError.declined)
        for _ in 0..<2 {
            await #expect(throws: PaymentError.expired) { try await payment.value }
        }
        let recovered = Resumable<Int>("recovery", resume: { _ in
            Step("authorize", provider.authorize)
        })
        recovered.resume(returning: 2)
        await #expect(throws: PaymentError.declined) { try await recovered.value }
    }

    @Test("Inline replacement matches a named plan and joins its cleanup")
    func planIdentity() async throws {
        let session = Scope()
        let started = Resumable<Void>("started")
        let hold = Resumable<Void>("hold")
        let returned = Resumable<Void>("returned")
        let payment = Plan("payment") {
            Step("present") {
                started.resume()
                try? await hold.value
                returned.resume()
            }
        }
        let first = Task { try await session.run(payment, policy: .reuse) }
        try await started.value
        try await session.run("payment", policy: .replace) {}
        #expect(returned.state.isTerminal)
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await session.cancel()
    }

    @Test("A callback with a typed result can settle a reused operation")
    func callbackIdentity() async throws {
        let session = Scope()
        let first = session.begin(Resumable<Int>("payment"), policy: .reuse)
        let reused = session.begin(Resumable<Int>("payment"), policy: .reuse)
        #expect(first === reused)
        let reply: @Sendable (Result<Int, PaymentError>) -> Void = reused.resume(with:)
        reply(.failure(.declined))
        await #expect(throws: PaymentError.declined) { try await first.value }
        await session.cancel()
    }

    @Test("Events retain the scope reason when embedded in a plan")
    func eventCancellation() async throws {
        let scope = Scope()
        let unlock = scope.begin(Resumable<Void>("unlock"))
        let reader = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await unlock.value
        }
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        #expect(!unlock.state.isTerminal)
        await scope.cancel()
        let plan = Plan { unlock }
        await #expect(throws: CancellationReason.scopeEnded) { try await plan.run() }
    }

    @Test("A nested event keeps the original domain error in failure and progress")
    func nestedEvent() async throws {
        let event = Resumable<Void>("approval")
        event.resume(throwing: PaymentError.declined)
        let boot = Bootstrap {
            Plan { event }
            Step("unreached") { Issue.record("Should stop") }
        }
        boot.start()
        await #expect(throws: PaymentError.declined) { try await boot.waitUntilReady() }
        var progress = boot.progress.makeAsyncIterator()
        let step = try #require(await progress.next())
        guard case .failed(let failure) = step.phase else {
            Issue.record("Missing failure")
            return
        }
        #expect(failure.error as? PaymentError == .declined)
        #expect(failure.errorType == "PaymentError")
    }
}
