import Hajime
import Testing

private let shared = Step("shared") {}
private struct Boot: Resident {
    var steps: Startup {
        shared
        Parallel {
            Background { Step("side") {} }
            Step("required") { @MainActor app in _ = app.definition }
        }
        Background(waitingUpTo: .seconds(1)) {
            Parallel {
                Step("one") {}.when { false }
                Step("two") {}
            }
        }
    }
}

private struct Reply: Sendable { let code: Int }

private protocol ReplyFlow: Ephemeral where Body == Steps<Value, Reply> {
    associatedtype Value: Sendable = Body.Output
}

private struct Link: ReplyFlow {
    let id: Int
    var steps: Steps<Int, Reply> {
        shared
        Awaiting { .handled($0) } then: { reply in
            Step("confirm") { flow in _ = flow.definition.id }
            Step("answer") { reply.code }
        }
    }
}

@Test @MainActor func customProtocolInfersValueFromSteps() async throws {
    let app = Hajime.start(Root())
    @MainActor func run<F: ReplyFlow>(_ flow: F) async throws -> F.Value {
        let work = app.spawn(flow)
        work.send(Reply(code: 42))
        return try await work.value
    }
    let code: Int = try await run(Link(id: 1))
    #expect(code == 42)
    await app.stop()
}

private protocol OutsideWait: Ephemeral where Body == Steps<Value, Result<Value, any Error>> {
    associatedtype Value: Sendable
    @MainActor var steps: Steps<Value, Result<Value, any Error>> { get }
}

extension OutsideWait {
    @MainActor @Builder<Self, Body> var steps: Body {
        Awaiting { .handled($0) } then: { result in Step("receive") { try result.get() } }
    }
}

private struct ConsentWait: OutsideWait {
    typealias Value = Bool
}

private struct CodeWait: OutsideWait {
    var steps: Steps<String, Result<String, any Error>> {
        Awaiting { .handled($0) } then: { result in Step("normalize") { try result.get().uppercased() } }
    }
}

@Test @MainActor func defaultStepsAndInferredCustomStepsShareAProtocol() async throws {
    let app = Hajime.start(Root())
    @MainActor func run<W: OutsideWait>(_ wait: W, answer: W.Value) async throws -> W.Value {
        let work = app.spawn(wait)
        #expect(!work.hasAcceptedAnswer)
        work.send(Result<W.Value, any Error>.success(answer))
        #expect(work.hasAcceptedAnswer)
        return try await work.value
    }

    let consent: Bool = try await run(ConsentWait(), answer: true)
    let code: String = try await run(CodeWait(), answer: "abc")
    #expect(consent)
    #expect(code == "ABC")
    await app.stop()
}

@Test @MainActor func declarationsInferAnswerAndOwner() {
    _ = Boot().steps
    _ = Link(id: 2).steps
}

@MainActor private final class Account {
    var signedIn = false
    var loadedProfile = false
}

private struct Restore: Resident {
    let account: Account

    var steps: Startup {
        Step("restore") { @MainActor in account.signedIn = true }
        Parallel {
            if account.signedIn {
                Step("already-signed-in") { _ = Issue.record("Unexpected declaration") }
            }
            Step("profile") { @MainActor in account.loadedProfile = true }
                .when { @MainActor in account.signedIn }
            Step("guest") { _ = Issue.record("Expected a restored account") }
                .when { @MainActor in !account.signedIn }
        }
    }
}

@Test @MainActor func builderReadsAtRegistrationAndWhenReadsAtExecution() async throws {
    let account = Account()
    let app = Hajime.start(Restore(account: account))
    #expect(app.stepCount == 3)
    try await app.ready()
    #expect(account.loadedProfile)
    await app.stop()
    var skipped: [String] = []
    for await step in app.progress {
        if case .skipped = step.phase { skipped.append(step.name) }
    }
    #expect(skipped == ["guest"])
}

private struct Confirm: Ephemeral {
    let account: Account

    var steps: Steps<Int, Int> {
        Step("prepare") { @MainActor in account.signedIn = true }
        Awaiting { .handled($0) } then: { answer in
            if account.signedIn {
                Step("confirm") {
                    let isolation = #isolation
                    #expect(isolation == nil)
                    return answer
                }
            } else {
                Step("guest") { 0 }
            }
        }
    }
}

@Test @MainActor func continuationReadsCurrentStateAndKeepsOperationIsolation() async throws {
    let app = Hajime.start(Root())
    let account = Account()
    let live = app.spawn(Confirm(account: account))
    live.send(7)
    #expect(try await live.value == 7)

    let restored = app.spawn(Confirm(account: Account()), from: .awaiting)
    restored.send(8)
    #expect(try await restored.value == 0)
    await app.stop()
}

@Test @MainActor func executionIsThePublicTypeForEveryLifetime() async throws {
    let level: Hajime.DebugLogLevel = Hajime.debug
    Hajime.debug = level
    let app: Execution<Root> = Hajime.start(Root())
    let session: Execution<Session> = app.spawn(Session())
    let active: Execution<Session> = try await app[ready: Session.self, timeout: .seconds(2)]
    #expect(active === session)
    let pending: Execution<Link> = session.spawn(Link(id: 1))
    let resumed: Execution<Link> = session.spawn(Link(id: 1), from: .awaiting)
    session.send(Reply(code: 7))
    #expect(resumed !== pending)
    #expect(session[current: Link.self] === resumed)
    #expect(resumed.hasAcceptedAnswer)
    await #expect(throws: CancellationReason.replaced) { try await pending.value }
    #expect(try await resumed.value == 7)
    #expect(resumed.isTerminal)
    #expect(session[current: Link.self] == nil)
    await app.stop()
}
