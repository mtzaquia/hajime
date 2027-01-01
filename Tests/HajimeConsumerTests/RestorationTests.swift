import Hajime
import Observation
import Testing

private struct Receipt: Sendable { let id: String }
private enum PaymentReturn: Sendable {
    case authorized
    case captured(receiptID: String)
}

private struct Checkout: Ephemeral {
    let id: String
    let fetchReceipt: @Sendable (String) async throws -> Receipt
    let capture: @Sendable (String) async throws -> Receipt

    var steps: Steps<Receipt, PaymentReturn> {
        Awaiting { .handled($0) } then: { reply in complete(reply) }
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
    live.send(PaymentReturn.authorized)
    #expect(try await live.value.id == "new")
    let restored = app.spawn(checkout("second"), from: .awaiting)
    app.send(PaymentReturn.captured(receiptID: "existing"))
    #expect(try await restored.value.id == "existing")
    var names: [String] = []
    for await step in restored.progress { names.append(step.name) }
    #expect(names == ["fetch-receipt"])
    await app.stop()
}

private struct Answer: Sendable { let code: Int }
private struct Payment: Ephemeral {
    let id: Int
    let log: Log
    var steps: Steps<Int, Answer> {
        Step("open") { @MainActor in log.entries.append(id) }
        Awaiting { .handled($0) } then: { reply in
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
    #expect(!live.hasAcceptedAnswer)
    #expect(live.stepCount == 1)
    app.send(Answer(code: 6))
    #expect(live.hasAcceptedAnswer)
    #expect(live.outcome == nil)
    app.send(Answer(code: 7))
    live.send(Answer(code: 8))
    #expect(try await live.value == 11)
    #expect(log.entries == [5, 100, 6])
    #expect(live.stepCount == 3)
    #expect(live.hasAcceptedAnswer)
    live.send(Answer(code: 9))
    #expect(try await live.value == 11)
    await app.stop()
    let rejected = app.spawn(payment, from: .awaiting)
    #expect(rejected.isTerminal)
    #expect(!rejected.hasAcceptedAnswer)
}

@Test @MainActor func coldReturnSkipsPreparation() async throws {
    let app = Hajime.start(Root())
    let log = Log()
    let payment = Payment(id: 7, log: log)
    let restored = app.spawn(payment, from: .awaiting)
    app.send(Answer(code: 1))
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
            Awaiting { .handled($0) } then: { answer in Step("capture") { answer } }
        }
    }
    let app = Hajime.start(Root())
    let work = app.spawn(FailureCase())
    work.send(1)
    await #expect(throws: Problem.offline) { try await work.value }
    #expect(work.hasAcceptedAnswer)
    let unanswered = app.spawn(FailureCase())
    await #expect(throws: Problem.offline) { try await unanswered.value }
    #expect(!unanswered.hasAcceptedAnswer)
    await app.stop()
}

@Test @MainActor func restoringDuringTeardownRegistersImmediatelyAndJoinsThePreviousCleanup() async throws {
    struct Consent: Ephemeral {
        let gate: Gate
        let log: Log
        var steps: Steps<Void, Void> {
            Awaiting { .handled($0) } then: { _ in
                Step("ack") { @MainActor in log.entries.append(1) }
            }
        }
        @MainActor func onStop(_ outcome: Outcome) async {
            await gate.wait()
            log.entries.append(2)
        }
    }
    let app = Hajime.start(Root())
    let work = app.spawn(Consent(gate: Gate(), log: Log()))
    try await until { if case .awaiting = work.state { true } else { false } }
    #expect(!work.hasAcceptedAnswer)
    work.send(())
    #expect(work.hasAcceptedAnswer)
    try await until { work.outcome != nil }
    #expect(!work.isTerminal)
    #expect(work.hasAcceptedAnswer)
    app.send(())
    #expect(app[current: Consent.self] == nil)
    let restored = app.spawn(work.definition, from: .awaiting)
    #expect(app[current: Consent.self] === restored)
    #expect(restored !== work)
    #expect(!restored.hasAcceptedAnswer)
    app.send(())
    #expect(restored.hasAcceptedAnswer)
    #expect(restored.outcome == nil)
    await work.definition.gate.release()
    try await work.value
    try await restored.value
    #expect(work.definition.log.entries == [1, 2, 1, 2])
    await app.stop()
}

@Test @MainActor func optionalAnswerAndOptionalOutput() async throws {
    struct OptionalResult: Ephemeral {
        var steps: Steps<Int?, Int?> { Awaiting { .handled($0) } then: { answer in Step("end") { answer } } }
    }
    let app = Hajime.start(Root())
    let work = app.spawn(OptionalResult(), from: .awaiting)
    work.send(Int?.none)
    #expect(work.hasAcceptedAnswer)
    #expect(try await work.value == nil)
    await app.stop()
}

private struct Return: Sendable {
    let id: Int
    let code: String
}

private struct Transfer: Ephemeral {
    let id: Int
    let log: Log
    var steps: Steps<String, Return> {
        Step("prepare") { @MainActor in log.entries.append(100) }
        Awaiting { event in
            if event.id == id {
                log.entries.append(id)
                return .handled(event.code)
            }
            return .passed
        } then: { code in
            Step("confirm") { @MainActor in
                log.entries.append(200)
                return code
            }
        }
    }
}

private struct Fallback: Resident {
    let log: Log
    var events: Events {
        .on(Return.self) { event in
            log.entries.append(-event.id)
            return .handled
        }
    }
}

@Test @MainActor func restoredInterceptorsMatchBeforeOrdinaryHandlersAndConsumeDuplicates() async throws {
    let log = Log()
    let app = Hajime.start(Fallback(log: log))
    try await app.ready()
    let older = app.spawn(Transfer(id: 1, log: log), from: .awaiting)
    let newer = app.spawn(Session()).spawn(Transfer(id: 2, log: log), from: .awaiting)
    try await until { if case .awaiting = older.state { true } else { false } }
    // A newer ordinary handler would hide both operations if matching had no priority.
    try await app.spawn(Fallback(log: log)).ready()
    app.send(Return(id: 1, code: "first"))
    app.send(Return(id: 1, code: "duplicate"))
    app.send(Return(id: 3, code: "unrelated"))
    #expect(log.entries == [1, 1, -3])
    #expect(try await older.value == "first")
    #expect(!newer.isTerminal)
    app.send(Return(id: 1, code: "late"))
    app.send(Return(id: 2, code: "second"))
    #expect(try await newer.value == "second")
    #expect(log.entries == [1, 1, -3, 200, -1, 2, 200])
    await app.stop()
}

@Test @MainActor func queuedEventsReachNewInterceptorsInOrderWithoutRecheckingEarlierPasses() async throws {
    struct Boot: Resident {
        let gate: Gate
        var steps: Startup { Step("hold") { await gate.wait() } }
    }
    struct Observer: Ephemeral {
        let log: Log
        var steps: Steps<Void, Return> {
            Awaiting { event -> EventMatch<Int> in
                log.entries.append(-event.id)
                return .passed
            } then: { _ in Step("unused") {} }
        }
    }
    let log = Log()
    let gate = Gate()
    let app = Hajime.start(Boot(gate: gate))
    app.spawn(Observer(log: log))
    app.send(Return(id: 1, code: "first"))
    app.send(Return(id: 1, code: "duplicate"))
    let work = app.spawn(Transfer(id: 1, log: log), from: .awaiting)
    #expect(log.entries == [-1, -1])
    #expect(!work.hasAcceptedAnswer)
    await gate.release()
    try await app.ready()
    try await until { work.isTerminal }
    #expect(try await work.value == "first")
    #expect(work.hasAcceptedAnswer)
    #expect(log.entries == [-1, -1, 1, 1, 200])
    await app.stop()
}

@Test @MainActor func replacementCanInterceptDuringRegistration() async throws {
    let log = Log()
    let app = Hajime.start(Root())
    let original = app.spawn(Transfer(id: 1, log: log))
    withObservationTracking {
        _ = original.state
    } onChange: {
        MainActor.assumeIsolated { app.send(Return(id: 1, code: "early")) }
    }
    let replacement = app.spawn(original.definition)
    #expect(log.entries == [1])
    try await until { replacement.isTerminal }
    #expect(try await replacement.value == "early")
    #expect(log.entries == [1, 100, 200])
    await app.stop()
}

@Test @MainActor func restorationWithoutAnEventCanBeStoppedAndDoesNotInterceptLater() async throws {
    let log = Log()
    let app = Hajime.start(Fallback(log: log))
    try await app.ready()
    let restored = app.spawn(Transfer(id: 1, log: log), from: .awaiting)
    try await until { if case .awaiting = restored.state { true } else { false } }
    #expect(log.entries.isEmpty)
    await restored.stop()
    app.send(Return(id: 1, code: "late"))
    #expect(!restored.hasAcceptedAnswer)
    #expect(log.entries == [-1])
    await #expect(throws: CancellationReason.explicit) { try await restored.value }
    await app.stop()
}

@Test @MainActor func cancelledReaderLeavesRestoredMatchForOtherReaders() async throws {
    let app = Hajime.start(Root())
    let restored = app.spawn(Transfer(id: 1, log: Log()), from: .awaiting)
    try await until { if case .awaiting = restored.state { true } else { false } }
    let cancelled = Task { try await restored.value }
    let surviving = Task { try await restored.value }
    cancelled.cancel()
    await #expect(throws: CancellationReason.reader) { try await cancelled.value }
    app.send(Return(id: 1, code: "ok"))
    try await until { restored.isTerminal }
    #expect(try await surviving.value == "ok")
    #expect(try await restored.value == "ok")
    await app.stop()
}

@Test @MainActor func callbackQueuedBeforeRestorationWinsOverLiveDuplicate() async throws {
    let log = Log()
    let app = Hajime.start(Fallback(log: log))
    app.send(Return(id: 2, code: "unrelated"))
    app.send(Return(id: 1, code: "first"))
    let session = app.spawn(Session())
    let work = session.spawn(Transfer(id: 1, log: log), from: .awaiting)
    app.send(Return(id: 1, code: "duplicate"))

    // Both matches happened synchronously, while ordinary delivery still waits.
    #expect(log.entries == [1, 1])
    try await app.ready()
    #expect(try await work.value == "first")
    #expect(log.entries.filter { $0 < 0 } == [-2])
    await app.stop()
}

@Test @MainActor func onlyNewMatchersSeeEarlierPassesAndOnlyForTheirOwnEventType() async throws {
    struct Filter: Ephemeral {
        let id: Int
        let log: Log
        var steps: Steps<Int, Int> {
            Awaiting { event in
                log.entries.append(event)
                return event == id ? .handled(event) : .passed
            } then: { answer in Step("use") { answer } }
        }
    }
    let app = Hajime.start(Root())
    let a = Log()
    let b = Log()
    app.send("ignored")
    app.send(1)
    let first = app.spawn(Filter(id: 2, log: a), from: .awaiting)
    app.send(2)
    let second = app.spawn(Session()).spawn(Filter(id: 1, log: b), from: .awaiting)
    app.send(3)
    #expect(a.entries == [1, 2, 3])
    #expect(b.entries == [1, 3])
    try await app.ready()
    #expect(try await first.value == 2)
    #expect(try await second.value == 1)
    #expect(a.entries == [1, 2, 3])
    #expect(b.entries == [1, 3])
    await app.stop()
}

@Test @MainActor func replacementDuringResumeDoesNotBuildAnObsoleteContinuation() async throws {
    struct Wait: Ephemeral {
        let log: Log
        @MainActor func recordBuild() -> Step<Void, Void> {
            log.entries.append(1)
            return Step("continue") {}
        }
        var steps: Steps<Void, Int> {
            Awaiting { .handled($0) } then: { _ in recordBuild() }
        }
    }
    let app = Hajime.start(Root())
    let log = Log()
    let original = app.spawn(Wait(log: log))
    try await until { if case .awaiting = original.state { true } else { false } }
    withObservationTracking {
        _ = original.state
    } onChange: {
        MainActor.assumeIsolated { _ = app.spawn(Wait(log: log)) }
    }
    original.send(1)
    await #expect(throws: CancellationReason.replaced) { try await original.value }
    #expect(log.entries.isEmpty)
    await app.stop()
}

@Test @MainActor func acceptanceIsObservableOnceAndIndependentOfCompletion() async throws {
    let app = Hajime.start(Root())
    let work = app.spawn(Transfer(id: 1, log: Log()), from: .awaiting)
    let notifications = Log()
    withObservationTracking {
        _ = work.hasAcceptedAnswer
    } onChange: {
        MainActor.assumeIsolated {
            #expect(work.hasAcceptedAnswer)
            notifications.entries.append(1)
        }
    }

    try await until { if case .awaiting = work.state { true } else { false } }
    app.send(Return(id: 2, code: "unrelated"))
    #expect(!work.hasAcceptedAnswer)
    #expect(notifications.entries.isEmpty)
    app.send(Return(id: 1, code: "first"))
    #expect(notifications.entries == [1])
    #expect(work.outcome == nil)

    withObservationTracking {
        _ = work.hasAcceptedAnswer
    } onChange: {
        Issue.record("Duplicates and teardown must not republish acceptance")
    }
    work.send(Return(id: 1, code: "duplicate"))
    #expect(try await work.value == "first")
    #expect(work.hasAcceptedAnswer)
    await app.stop()
}

@Test(arguments: [false, true])
@MainActor func replacingAnAnsweredExecutionStartsWithAFreshWait(restoring: Bool) async throws {
    let app = Hajime.start(Root())
    let initial = app.spawn(Transfer(id: 1, log: Log()))
    initial.send(Return(id: 1, code: "first"))
    let replacement = restoring
        ? app.spawn(initial.definition, from: .awaiting)
        : app.spawn(initial.definition)
    #expect(initial.info.id != replacement.info.id)
    #expect(initial.hasAcceptedAnswer)
    #expect(!replacement.hasAcceptedAnswer)
    app.send(Return(id: 1, code: "second"))
    #expect(replacement.hasAcceptedAnswer)
    await #expect(throws: CancellationReason.replaced) { try await initial.value }
    #expect(try await replacement.value == "second")
    #expect(initial.definition.log.entries == (restoring ? [1, 1, 200] : [1, 1, 100, 200]))
    await app.stop()
}

@Test @MainActor func restoringAnotherTransactionReplacesItsMatcherAndPassesStaleCallbacks() async throws {
    let log = Log()
    let app = Hajime.start(Fallback(log: log))
    try await app.ready()
    let original = app.spawn(Transfer(id: 1, log: log), from: .awaiting)
    let current = app.spawn(Transfer(id: 2, log: log), from: .awaiting)
    #expect(app[current: Transfer.self] === current)
    app.send(Return(id: 1, code: "stale"))
    #expect(!original.hasAcceptedAnswer)
    #expect(!current.hasAcceptedAnswer)
    #expect(log.entries == [-1])
    app.send(Return(id: 2, code: "valid"))
    await #expect(throws: CancellationReason.replaced) { try await original.value }
    #expect(try await current.value == "valid")
    #expect(log.entries == [-1, 2, 200])
    await app.stop()
}
