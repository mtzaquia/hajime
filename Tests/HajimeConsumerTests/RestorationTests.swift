import Hajime
import Testing

private struct Receipt: Sendable { let id: String }
private enum PaymentReturn: Sendable {
    case authorized
    case captured(receiptID: String)
}

private struct Checkout: Ephemeral, Swappable {
    let id: String
    let fetchReceipt: @Sendable (String) async throws -> Receipt
    let capture: @Sendable (String) async throws -> Receipt

    var steps: Steps<Receipt, PaymentReturn> {
        Awaiting { reply in complete(reply) }
    }

    @StepBuilder
    private func complete(_ reply: PaymentReturn) -> Steps<Receipt> {
        if case .captured(let receiptID) = reply {
            Step("fetch-receipt") { try await fetchReceipt(receiptID) }
        } else {
            Step("capture") { try await capture(id) }
        }
    }
}

@Test @MainActor func capturedPaymentOnlyFetchesItsReceipt() async throws {
    let app = Hajime.start(Root())
    func checkout(_ id: String) -> Checkout {
        Checkout(
            id: id,
            fetchReceipt: { Receipt(id: $0) },
            capture: { transaction in
                #expect(transaction == "first")
                return Receipt(id: "new")
            }
        )
    }
    let live = app.spawn(checkout("first"))
    #expect(live.resume(with: .authorized))
    #expect(try await live.value.id == "new")
    let restored = try #require(app.resume(checkout("second"), with: .captured(receiptID: "existing")))
    #expect(try await restored.value.id == "existing")
    var names: [String] = []
    for await step in restored.progress { names.append(step.name) }
    #expect(names == ["fetch-receipt"])
    await app.stop()
}

private struct Answer: Sendable { let code: Int }
private struct Payment: Ephemeral, Swappable {
    let id: Int
    let log: Log
    var steps: Steps<Int, Answer> {
        Step("open") { @MainActor in log.entries.append(id) }
        Awaiting { reply in
            if reply.code > 1 { Step("verify") { @MainActor in log.entries.append(100) } }
            Step("capture") { @MainActor payment in
                log.entries.append(reply.code)
                return payment.definition.id + reply.code
            }
        }
    }
}

@Test @MainActor func earlyAnswerIsReservedOnce() async throws {
    let app = Hajime.start(Root())
    let log = Log()
    let payment = Payment(id: 5, log: log)
    let live = app.spawn(payment)
    #expect(live.stepCount == 1)
    let match = app.resume(payment, with: Answer(code: 6))
    #expect(match === live)
    #expect(app.resume(payment, with: Answer(code: 7)) == nil)
    #expect(!live.resume(with: Answer(code: 8)))
    #expect(try await live.value == 11)
    #expect(log.entries == [5, 100, 6])
    #expect(live.stepCount == 3)
    #expect(!live.resume(with: Answer(code: 9)))
    #expect(try await live.value == 11)
    await app.stop()
    #expect(app.resume(payment, with: Answer(code: 10)) == nil)
}

@Test @MainActor func coldReturnSkipsPreparation() async throws {
    let app = Hajime.start(Root())
    let log = Log()
    let payment = Payment(id: 7, log: log)
    let restored = try #require(app.resume(payment, with: Answer(code: 1)))
    let states = restored.stateUpdates
    #expect(try await restored.value == 8)
    #expect(log.entries == [1])
    #expect(restored.stepCount == 2)
    for await state in states {
        if case .awaiting = state { Issue.record("already answered") }
    }
    var names: [String] = []
    for await step in restored.progress {
        if case .skipped = step.phase { names.append(step.name) }
    }
    #expect(names == ["open"])
    await app.stop()
}

@Test @MainActor func earlyAnswerCannotOverridePreparationError() async throws {
    struct FailureCase: Ephemeral {
        var steps: Steps<Int, Int> {
            Step("open") { throw Problem.offline }
            Awaiting { answer in Step("capture") { answer } }
        }
    }
    let app = Hajime.start(Root())
    let work = app.spawn(FailureCase())
    #expect(work.resume(with: 1))
    await #expect(throws: Problem.offline) { try await work.value }
    await app.stop()
}

@Test @MainActor func duplicateWhileStoppingCannotResurrect() async throws {
    struct Consent: Ephemeral, Swappable {
        let gate: Gate
        var steps: Steps<Void, Void> { Awaiting { _ in Step("ack") {} } }
        func onStop(_ outcome: Outcome) async { await gate.wait() }
    }
    let app = Hajime.start(Root())
    let work = app.spawn(Consent(gate: Gate()))
    try await until { if case .awaiting = work.state { true } else { false } }
    #expect(work.resume(with: ()))
    try await until { work.outcome != nil }
    #expect(!work.isTerminal)
    #expect(app.resume(work.definition, with: ()) == nil)
    await work.definition.gate.release()
    try await work.value
    await app.stop()
}

@Test @MainActor func optionalAnswerAndOptionalOutput() async throws {
    struct OptionalResult: Ephemeral, Swappable {
        var steps: Steps<Int?, Int?> { Awaiting { answer in Step("end") { answer } } }
    }
    let app = Hajime.start(Root())
    let work = try #require(app.resume(OptionalResult(), with: nil))
    #expect(try await work.value == nil)
    await app.stop()
}
