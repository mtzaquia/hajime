import Hajime
import Testing

private struct Link: Sendable { let id: Int }

private struct Run: Resident {
    let log: Log
    var gate: Gate?
    var fails = false

    var steps: Startup {
        Step("open") {
            if let gate { await gate.wait() }
            if fails { throw Problem.offline }
        }
    }

    var events: Events {
        .on(Link.self) { link in
            log.entries.append(link.id)
            return .handled
        }
        .on(Int.self) { value in
            log.entries.append(-value)
            return .handled
        }
    }
}

@Test @MainActor func discardUsesOnlyTheOriginalRouteAndLeavesBufferedLinksAlone() async throws {
    let entry = Hajime.start(Root())
    try await entry.ready()
    let log = Log()
    entry.send(Link(id: 1), unclaimed: .bufferLatest)
    entry.send(Link(id: 2), unclaimed: .discard)
    entry.send(Link(id: 3))

    let gate = Gate()
    let run = entry.spawn(Run(log: log, gate: gate))
    entry.send(Link(id: 4), unclaimed: .discard)
    entry.send(Link(id: 5))
    #expect(log.entries.isEmpty)
    await gate.release()
    try await run.ready()
    #expect(log.entries == [1, 4, 5])
    await entry.stop()
}

@Test @MainActor func coldLinksSurviveMissingFailedAndReplacedReceivers() async throws {
    let entry = Hajime.start(Root())
    entry.send(Link(id: 1), unclaimed: .bufferLatest)
    entry.send(Link(id: 2), unclaimed: .bufferLatest)
    try await entry.ready()
    let log = Log()
    let failed = entry.spawn(Run(log: log, fails: true))
    await #expect(throws: Problem.offline) { try await failed.ready() }
    let gate = Gate()
    let locked = entry.spawn(Run(log: log, gate: gate))
    try await until { !locked.startupProgress.isEmpty }
    let next = entry.spawn(Run(log: log))
    #expect(log.entries.isEmpty)
    await gate.release()
    try await next.ready()
    #expect(log.entries == [2])
    try await entry.spawn(Run(log: log)).ready()
    #expect(log.entries == [2])
    await entry.stop()
}

@Test @MainActor func bufferLatestOnlyReplacesTheSameTypeFromTheSameSender() async throws {
    let root = Hajime.start(Root())
    let entry = root.spawn(Session())
    try await root.ready()
    try await entry.ready()
    let log = Log()
    let run = entry.spawn(Run(log: log))
    root.send(Link(id: 1), unclaimed: .bufferLatest)
    entry.send(Link(id: 2), unclaimed: .bufferLatest)
    entry.send(3, unclaimed: .bufferLatest)
    entry.send(Link(id: 4))
    entry.send(Link(id: 5), unclaimed: .bufferLatest)
    try await run.ready()
    #expect(log.entries == [1, -3, 4, 5])
    await root.stop()
}

@Test @MainActor func lockDuringStartupKeepsOnlyTheLatestUnclaimedLink() async throws {
    let entry = Hajime.start(Root())
    try await entry.ready()
    let log = Log()
    let gate = Gate()
    let run = entry.spawn(Run(log: log, gate: gate))
    try await until { !run.startupProgress.isEmpty }
    entry.send(Link(id: 1), unclaimed: .bufferLatest)
    entry.send(Link(id: 2), unclaimed: .bufferLatest)
    entry.send(Link(id: 3), unclaimed: .discard)
    let replacement = entry.spawn(Run(log: log))
    await gate.release()
    try await replacement.ready()
    #expect(log.entries == [2])
    await entry.stop()
}

private struct Window: Resident {
    let app: Execution<Root>
    let log: Log
    var gate: Gate?
    var work: Gate?

    var steps: Startup {
        if let gate { Step("unlock") { await gate.wait() } }
    }

    var events: Events {
        .on(Link.self) { link in
            log.entries.append(-link.id)
            if link.id == 2 {
                return .handle(when: app[ready: Workspace.self]) { window, space in
                    #expect(window.isReady && space.isReady)
                    log.entries.append(space.definition.id)
                }
            }
            return .handle(when: app[ready: Session.self]) { window, session in
                #expect(window.isReady && session.isReady)
                log.entries.append(link.id)
                if let work { await work.wait() }
            }
        }
        .on(Int.self) { value in
            log.entries.append(value)
            return .handled
        }
    }
}

@Test @MainActor func replacingABufferedLinkRechecksConditionsWithoutBlockingOtherEvents() async throws {
    let entry = Hajime.start(Root())
    let app = Hajime.start(Root())
    try await entry.ready()
    let log = Log()
    let run = entry.spawn(Window(app: app, log: log))
    try await run.ready()
    entry.send(Link(id: 1), unclaimed: .bufferLatest)
    entry.send(10)
    entry.send(Link(id: 2), unclaimed: .bufferLatest)
    #expect(log.entries == [-1, 10, -2])
    try await app.spawn(Workspace(id: 20)).ready()
    try await until { log.entries.contains(20) }
    try await app.spawn(Session()).ready()
    await entry.stop()
    #expect(log.entries == [-1, 10, -2, 20])
    await app.stop()
}

@Test @MainActor func aRelockInvalidatesTheDecisionUntilBothRootsAreReadyAgain() async throws {
    let entry = Hajime.start(Root())
    let app = Hajime.start(Root())
    try await entry.ready()
    let first = Log()
    let second = Log()
    try await entry.spawn(Window(app: app, log: first)).ready()
    entry.send(Link(id: 1), unclaimed: .bufferLatest)
    #expect(first.entries == [-1])
    let gate = Gate()
    let replacement = entry.spawn(Window(app: app, log: second, gate: gate))
    try await app.spawn(Session()).ready()
    #expect(first.entries == [-1] && second.entries.isEmpty)
    await app[current: Session.self]?.stop()
    await gate.release()
    try await replacement.ready()
    #expect(second.entries == [-1])
    try await app.spawn(Session()).ready()
    try await until { second.entries == [-1, 1] }
    #expect(first.entries == [-1])
    await entry.stop()
    await app.stop()
}

@Test @MainActor func claimedWorkIsNeverReplayedOrReplaced() async throws {
    let entry = Hajime.start(Root())
    let app = Hajime.start(Root())
    try await entry.ready()
    try await app.spawn(Session()).ready()
    let log = Log()
    let gate = Gate()
    try await entry.spawn(Window(app: app, log: log, work: gate)).ready()
    entry.send(Link(id: 1), unclaimed: .bufferLatest)
    try await until { log.entries == [-1, 1] }
    entry.send(Link(id: 3), unclaimed: .bufferLatest)
    try await until { log.entries == [-1, 1, -3, 3] }
    let next = entry.spawn(Window(app: app, log: log))
    await gate.release()
    try await next.ready()
    #expect(log.entries == [-1, 1, -3, 3])
    await entry.stop()
    await app.stop()
}

@Test @MainActor func ordinaryConditionalEventsCanWaitIndependentlyForMultipleDependencies() async throws {
    struct Receiver: Resident {
        let first: Execution<Root>
        let second: Execution<Root>
        let log: Log
        var events: Events {
            .on(Int.self) { value in
                .handle(when: first[ready: Session.self], second[ready: Workspace.self]) { owner, session, space in
                    #expect(owner.isReady && session.isReady && space.isReady)
                    #expect(session === first[current: Session.self])
                    log.entries.append(value + space.definition.id)
                }
            }
        }
    }
    let first = Hajime.start(Root())
    let second = Hajime.start(Root())
    let log = Log()
    let owner = Hajime.start(Receiver(first: first, second: second, log: log))
    try await owner.ready()
    try await second.spawn(Workspace(id: 10)).ready()
    owner.send(1)
    owner.send(2)
    await second[current: Workspace.self]?.stop()
    try await first.spawn(Session()).ready()
    #expect(log.entries.isEmpty)
    try await second.spawn(Workspace(id: 20)).ready()
    try await until { log.entries.count == 2 }
    #expect(log.entries.sorted() == [21, 22])
    await owner.stop()
    await first.stop()
    await second.stop()
}

@Test @MainActor func earlyAnswersClaimBufferedEventsAndPassesAreNotRepeated() async throws {
    struct Prompt: Ephemeral {
        let log: Log
        var steps: Steps<Int, Link> {
            Awaiting { link in
                log.entries.append(-link.id)
                return link.id == 1 ? .handled(link.id) : .passed
            } then: { id in Step("return") { id } }
        }
    }
    struct Observer: Resident {
        let log: Log
        var events: Events {
            .on(Link.self) { link in
                log.entries.append(link.id * 10)
                return .passed
            }
        }
    }
    let log = Log()
    let entry = Hajime.start(Observer(log: log))
    let prompt = entry.spawn(Prompt(log: log))
    entry.send(Link(id: 1), unclaimed: .bufferLatest)
    #expect(prompt.hasAcceptedAnswer)
    entry.send(Link(id: 2), unclaimed: .bufferLatest)
    #expect(try await prompt.value == 1)
    try await entry.ready()
    try await entry.spawn(Run(log: log)).ready()
    #expect(log.entries == [-1, -2, 20, 2])
    await entry.stop()
}

@Test @MainActor func replacingABufferedEventReleasesItsPayloadAndShutdownClearsTheRest() async throws {
    final class Payload: Sendable {}
    struct Receiver: Resident {
        var events: Events { .on(Payload.self) { _ in .handled } }
    }
    let entry = Hajime.start(Root())
    try await entry.ready()
    let run = entry.spawn(Receiver())
    weak var first: Payload?
    weak var second: Payload?
    do {
        let payload = Payload()
        first = payload
        entry.send(payload, unclaimed: .bufferLatest)
    }
    #expect(first != nil)
    do {
        let payload = Payload()
        second = payload
        entry.send(payload, unclaimed: .bufferLatest)
    }
    #expect(first == nil && second != nil)
    await run.stop()
    #expect(second != nil)
    await entry.stop()
    #expect(second == nil)
}

@Test @MainActor func closingADependencyParentDropsTheEventWithoutPassingOrReplaying() async throws {
    final class Payload: Sendable {}
    struct Owner: Resident {
        var events: Events {
            .on(Payload.self) { _ in
                Issue.record("An impossible condition fell through to the parent")
                return .handled
            }
        }
    }
    struct Receiver: Resident {
        weak var app: Execution<Root>?
        var events: Events {
            .on(Payload.self) { _ in
                guard let app else {
                    Issue.record("A dropped link reached another receiver")
                    return .handled
                }
                return .handle(when: app[ready: Session.self]) { _, _ in
                    Issue.record("Delivered without a session")
                }
            }
        }
    }
    let entry = Hajime.start(Owner())
    try await entry.ready()
    var app: Execution<Root>? = Hajime.start(Root())
    let released = { [weak app] in app == nil }
    try await entry.spawn(Receiver(app: app)).ready()
    weak var pending: Payload?
    do {
        let payload = Payload()
        pending = payload
        entry.send(payload, unclaimed: .bufferLatest)
    }
    #expect(pending != nil)
    app = nil
    #expect(released())
    try await until { pending == nil }
    try await entry.spawn(Receiver(app: nil)).ready()
    await entry.stop()
}

@Test @MainActor func unconditionallyHandledWorkIsClaimedDuringTheDecision() async throws {
    struct Receiver: Resident {
        let log: Log
        var events: Events {
            .on(Int.self) { value in
                .handle { _ in log.entries.append(value) }
            }
        }
    }
    let entry = Hajime.start(Root())
    try await entry.ready()
    let log = Log()
    try await entry.spawn(Receiver(log: log)).ready()
    entry.send(1, unclaimed: .bufferLatest)
    entry.send(2, unclaimed: .bufferLatest)
    try await until { log.entries.count == 2 }
    #expect(log.entries.sorted() == [1, 2])
    await entry.stop()
}

@Test @MainActor func registrationsDuringAsyncPassCanReceiveAnUnclaimedEvent() async throws {
    struct Parent: Resident {
        let gate: Gate
        let log: Log
        var events: Events {
            .on(Link.self) { link in
                .pass { _ in
                    log.entries.append(-link.id)
                    await gate.wait()
                }
            }
        }
    }
    let log = Log()
    let gate = Gate()
    let entry = Hajime.start(Parent(gate: gate, log: log))
    try await entry.ready()
    entry.send(Link(id: 1), unclaimed: .bufferLatest)
    try await until { log.entries == [-1] }
    try await entry.spawn(Run(log: log)).ready()
    #expect(log.entries == [-1])
    await gate.release()
    try await until { log.entries == [-1, 1] }
    await entry.stop()
}

@globalActor private actor EventWorker {
    static let shared = EventWorker()
}

@Test @MainActor func eventWorkCanStillChooseAnExplicitActor() async throws {
    struct Receiver: Resident {
        let log: Log
        var events: Events {
            .on(Int.self) { value in
                .handle { @EventWorker _ in
                    let actor = #isolation
                    #expect(actor === EventWorker.shared)
                    await MainActor.run { log.entries.append(value) }
                }
            }
            .on(Link.self) { link in
                .pass { @EventWorker _ in
                    let actor = #isolation
                    #expect(actor === EventWorker.shared)
                    await MainActor.run { log.entries.append(link.id) }
                }
            }
        }
    }
    let log = Log()
    let receiver = Hajime.start(Receiver(log: log))
    try await receiver.ready()
    receiver.send(1)
    receiver.send(Link(id: 2))
    try await until { log.entries.sorted() == [1, 2] }
    await receiver.stop()
}

@Test @MainActor func mainActorNavigationRetainsTheOriginalRouteAcrossStartup() async throws {
    @MainActor protocol Route: AnyObject { func present() }
    @MainActor final class Account: Route {
        var opened = false
        func present() { opened = true }
    }
    @MainActor enum NavigationRequest { case route(any Route) }

    struct Receiver: Resident {
        let app: Execution<Root>
        var events: Events {
            .on(NavigationRequest.self) { request in
                .handle(when: app[ready: Session.self]) { _, _ in
                    switch request {
                    case .route(let route): route.present()
                    }
                }
            }
        }
    }

    let app = Hajime.start(Root())
    let entry = Hajime.start(Root())
    let account = Account()
    entry.send(NavigationRequest.route(account), unclaimed: .bufferLatest)
    try await entry.spawn(Receiver(app: app)).ready()
    #expect(!account.opened)
    try await app.spawn(Session()).ready()
    try await until { account.opened }
    await entry.stop()
    await app.stop()
}
