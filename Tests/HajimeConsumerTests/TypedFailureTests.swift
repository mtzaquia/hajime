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
private typealias Payment = Failable<PaymentError>

private struct Provider: Sendable {
    func authorize() async throws(PaymentError) { throw .declined }
    func capture(_ receipt: Int) async throws(PaymentError) { throw .expired }
}

@Suite("Typed execution through the public module", .timeLimit(.minutes(1)))
struct TypedFailureTests {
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
                    return Hajime.unwrap(error) as? LaunchError
                }
            }.value
            #expect(presented == expected)
        }
        await boot.cancel()
    }

    @Test("Unwrapping preserves error identity and removes only one failure wrapper")
    func unwrapFailure() {
        final class Problem: Error {}
        let original = Problem()
        let typed = ExecutionError<Problem>.failed(original)
        let erased: any Error = typed
        #expect(Hajime.unwrap(erased) as? Problem === original)
        #expect(Hajime.unwrap(original) as? Problem === original)
        let nested = ExecutionError<any Error>.failed(typed)
        #expect(Hajime.unwrap(nested) is ExecutionError<Problem>)
    }

    @Test("Unwrapping preserves Swift cancellation, Hajime reasons and dependency cycles")
    func unwrapControlErrors() {
        #expect(Hajime.unwrap(CancellationError()) is CancellationError)
        for reason in [CancellationReason.reader, .explicit, .replaced, .scopeEnded] {
            let error = ExecutionError<PaymentError>.cancelled(reason)
            #expect(Hajime.unwrap(error) as? ExecutionError<PaymentError> == error)
        }
        let cycle = ExecutionError<Never>.dependencyCycle
        #expect(Hajime.unwrap(cycle) as? ExecutionError<Never> == cycle)
    }

    @Test("A scoped plan preserves the domain through composition and function references")
    func composition() async throws {
        let session = Scope()
        let provider = Provider()
        let log = Step("log") {}
        let prepare = Failable<Never>.Plan { log }
        let charge = Payment.Plan {
            prepare
            Parallel {
                log
                Step("authorize", provider.authorize).when { true }
            }
        }
        let includeCharge = true
        let plan = Payment.Plan("payment") {
            if includeCharge { charge } else { log }
            for _ in 0..<2 { log }
        }
        do {
            try await session.run(plan, policy: .reuse)
            Issue.record("Expected failure")
        } catch {
            switch error {
            case .failed(.declined): break
            case .failed(.expired), .cancelled, .dependencyCycle: Issue.record("Wrong outcome")
            }
        }
        await session.cancel()
    }

    @Test("Resumable phases preserve typed errors and first failure wins")
    func phases() async {
        let provider = Provider()
        let initial = Payment.Resumable<Int>("initial") {
            Step("authorize", provider.authorize)
        }
        initial.resume(throwing: .expired)
        await #expect(throws: ExecutionError<PaymentError>.failed(.declined)) { try await initial.value }
        let payment = Payment.Resumable<Int>("payment") {
            Step("present") {}
        } resume: { receipt in
            Step("capture") { () throws(PaymentError) in
                try await provider.capture(receipt)
            }
        }
        payment.resume(with: .success(1))
        payment.resume(throwing: .declined)
        for _ in 0..<2 {
            await #expect(throws: ExecutionError<PaymentError>.failed(.expired)) { try await payment.value }
        }
        let recovered = Payment.Resumable<Int>("recovery", resume: { _ in
            Step("authorize", provider.authorize)
        })
        recovered.resume(returning: 2)
        await #expect(throws: ExecutionError<PaymentError>.failed(.declined)) { try await recovered.value }
    }

    @Test("Only matching plan failure types replace one another")
    func planIdentity() async throws {
        let session = Scope()
        let started = Resumable<Void>("started")
        let hold = Resumable<Void>("hold")
        let returned = Resumable<Void>("returned")
        let payment = Payment.Plan("payment") {
            Step("present") {
                started.resume()
                try? await hold.value
                returned.resume()
            }
        }
        let first = Task { try await session.run(payment, policy: .reuse) }
        try await started.value
        try await session.run("payment", policy: .replace) {}
        #expect(!returned.state.isTerminal)
        // If the untyped submission displaced the typed key, this replacement
        // would miss its predecessor and the original would succeed on release.
        try await session.run(Payment.Plan("payment") {}, policy: .replace)
        hold.resume()
        await #expect(throws: ExecutionError<PaymentError>.cancelled(.replaced)) { try await first.value }
        await session.cancel()
    }

    @Test("The failure type separates callbacks, including replacement")
    func callbackIdentity() async throws {
        let session = Scope()
        let typed = session.begin(Payment.Resumable<Int>("payment"), policy: .reuse)
        let reused = session.begin(Payment.Resumable<Int>("payment"), policy: .reuse)
        let other = session.begin(Resumable<Int>("payment"), policy: .replace)
        #expect(typed === reused)
        let reply: @Sendable (Result<Int, PaymentError>) -> Void = reused.resume(with:)
        reply(.failure(.declined))
        other.resume(returning: 42)
        #expect(try await other.value == 42)
        await #expect(throws: ExecutionError<PaymentError>.failed(.declined)) { try await typed.value }
        await session.cancel()
    }

    @Test("Caller cancellation and scope closure remain distinct even without domain failures")
    func never() async throws {
        let scope = Scope()
        let unlock = scope.begin(Failable<Never>.Resumable<Void>("unlock"))
        let reader = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await unlock.value
        }
        await #expect(throws: ExecutionError<Never>.cancelled(.reader)) { try await reader.value }
        #expect(!unlock.state.isTerminal)
        await scope.cancel()
        let payment = Payment.Plan { unlock }
        await #expect(throws: ExecutionError<PaymentError>.cancelled(.scopeEnded)) { try await payment.run() }
        let plan = Failable<Never>.Plan { unlock }
        do {
            try await plan.run()
            Issue.record("Expected cancellation")
        } catch {
            switch error {
            case .cancelled(let reason): #expect(reason == .scopeEnded)
            case .dependencyCycle: Issue.record("Unexpected cycle")
            }
            #expect(error.isCancellation)
            #expect(Hajime.isCancellation(error))
        }
        #expect(Hajime.isCancellation(CancellationError()))
        #expect(!Hajime.isCancellation(ExecutionError<PaymentError>.failed(.declined)))
        #expect(!Hajime.isCancellation(PaymentError.declined))
    }

    @Test("A heterogeneous parent keeps the original domain error in failure and progress")
    func heterogeneous() async throws {
        let event = Payment.Resumable<Void>("approval")
        event.resume(throwing: .declined)
        let boot = Bootstrap {
            Payment.Plan { event }
            Step("unreached") { Issue.record("Should stop") }
        }
        boot.start()
        do {
            try await boot.waitUntilReady()
            Issue.record("Expected failure")
        } catch {
            guard case .failed(let underlying) = error else {
                Issue.record("Wrong error")
                return
            }
            #expect(underlying as? PaymentError == .declined)
        }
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
