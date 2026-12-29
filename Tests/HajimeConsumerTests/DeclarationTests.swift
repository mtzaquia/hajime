import Hajime
import Testing

private let shared = Step("shared") {}
private struct Boot: Resident, Swappable {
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

private struct Link: ReplyFlow, Swappable {
    let id: Int
    var steps: Steps<Int, Reply> {
        shared
        Awaiting { reply in
            Step("confirm") { flow in _ = flow.definition.id }
            Step("answer") { reply.code }
        }
    }
}

@Test @MainActor func customProtocolInfersValueFromSteps() async throws {
    let app = Hajime.start(Root())
    @MainActor func run<F: ReplyFlow>(_ flow: F) async throws -> F.Value {
        let work = app.spawn(flow)
        try #require(work.resume(with: Reply(code: 42)))
        return try await work.value
    }
    let code: Int = try await run(Link(id: 1))
    #expect(code == 42)
    await app.stop()
}

@Test @MainActor func declarationsInferAnswerAndOwner() {
    let _: ByType = Boot().id
    let _: Int = Link(id: 1).id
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

private struct Confirm: Ephemeral, Swappable {
    let account: Account

    var steps: Steps<Int, Int> {
        Step("prepare") { @MainActor in account.signedIn = true }
        Awaiting { answer in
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
    #expect(live.resume(with: 7))
    #expect(try await live.value == 7)

    let restored = try #require(app.resume(Confirm(account: Account()), with: 8))
    #expect(try await restored.value == 0)
    await app.stop()
}

@Test @MainActor func executionIsThePublicTypeForEveryLifetime() async throws {
    let level: Hajime.DebugLogLevel = Hajime.debug
    Hajime.debug = level
    let app: Execution<Root> = Hajime.start(Root())
    let session: Execution<Session> = app.spawn(Session())
    let active: Execution<Session>? = app[Session.self]
    #expect(active === session)
    let pending: Execution<Link> = session.spawn(Link(id: 1))
    let resumed: Execution<Link>? = session.resume(Link(id: 1), with: Reply(code: 7))
    #expect(resumed === pending)
    #expect(try await pending.value == 7)
    await app.stop()
}
