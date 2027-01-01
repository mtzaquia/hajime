import Hajime
import Testing

private struct Trigger: Sendable {
    let send: @MainActor @Sendable () -> Void
}

private struct Fallback: Resident {
    let log: Log

    var events: Events {
        .on(Int.self) { value in
            log.entries.append(value)
            return .handled
        }
        .on(Trigger.self) { trigger in
            trigger.send()
            return .handled
        }
    }
}

@Test(arguments: [true, false])
@MainActor func closedDependencyEndsDeliveryBeforeReceiverReplacement(alreadyClosed: Bool) async throws {
    struct Receiver: Resident {
        let parent: Execution<Session>
        let log: Log

        var events: Events {
            .on(Int.self) { value in
                log.entries.append(-value)
                return .handle(when: parent[ready: Root.self]) { _, _ in
                    Issue.record("Cannot start with a closed dependency parent")
                }
            }
        }
    }

    let app = Hajime.start(Root())
    if alreadyClosed { await app.stop() }
    let parent = app.spawn(Session())
    let log = Log()
    let entry = Hajime.start(Fallback(log: log))
    try await entry.ready()
    let first = entry.spawn(Receiver(parent: parent, log: log))
    try await first.ready()
    entry.send(1, unclaimed: .bufferLatest)
    #expect(log.entries == [-1])

    // Both replacements are synchronous, before the waiter can resume.
    let next = app.spawn(Session())
    let replacement = entry.spawn(Receiver(parent: next, log: log))
    try await replacement.ready()
    #expect(log.entries == [-1])
    await entry.stop()
    await app.stop()
}

@Test @MainActor func replacingReceiverAlsoReplacesItsLocalConditions() async throws {
    @MainActor final class Context {
        weak var session: Execution<Session>?
    }
    struct Receiver: Resident {
        let context: Context
        let log: Log

        var events: Events {
            .on(Int.self) { value in
                guard let session = context.session else {
                    log.entries.append(value)
                    return .handled
                }
                log.entries.append(-value)
                return .handle(when: session[ready: Root.self]) { _, _ in
                    Issue.record("The receiver has been replaced")
                }
            }
        }
    }
    let entry = Hajime.start(Root())
    let log = Log()
    let context = Context()
    let first = entry.spawn(Receiver(context: context, log: log))
    context.session = first.spawn(Session())
    try await entry.ready()
    try await first.ready()
    entry.send(1, unclaimed: .bufferLatest)
    #expect(log.entries == [-1])
    try await entry.spawn(Receiver(context: Context(), log: log)).ready()
    #expect(log.entries == [-1, 1])
    await entry.stop()
}

@Test(arguments: [true, false])
@MainActor func releasingQueuedEventCanSendAgain(cold: Bool) async throws {
    @MainActor final class Event {
        let callback: () -> Void
        init(_ callback: @escaping () -> Void) { self.callback = callback }
        isolated deinit { callback() }
    }

    let log = Log()
    let entry = Hajime.start(Fallback(log: log))
    let trigger = Trigger { [weak entry] in
        entry?.send(Event { [weak entry] in entry?.send(1) })
    }
    if cold {
        trigger.send()
    } else {
        try await entry.ready()
        entry.send(trigger)
    }
    try await entry.ready()
    #expect(log.entries == [1])
    await entry.stop()
}

@Test @MainActor func replacingABufferedEventWhileJoiningAPredecessorReleasesTheOldHandler() async throws {
    final class Payload: Sendable {}
    struct Receiver: Ephemeral {
        let app: Execution<Root>
        var gate: Gate?

        var steps: Steps<Void, Bool> {
            Awaiting { _ in .handled(()) } then: { _ in Step("done") {} }
        }

        var events: Events {
            .on(Payload.self) { payload in
                .handle(when: app[ready: Session.self]) { _, _ in
                    _ = withExtendedLifetime(payload) { Issue.record("The session never started") }
                }
            }
        }

        func onStop(_ outcome: Outcome) async { await gate?.wait() }
    }

    let entry = Hajime.start(Root())
    let app = Hajime.start(Root())
    try await entry.ready()
    let gate = Gate()
    let first = entry.spawn(Receiver(app: app, gate: gate))
    entry.spawn(Receiver(app: app))
    weak var old: Payload?
    do {
        let payload = Payload()
        old = payload
        entry.send(payload, unclaimed: .bufferLatest)
    }
    #expect(old != nil)
    entry.send(Payload(), unclaimed: .bufferLatest)
    try await until("obsolete handler release") { old == nil }
    #expect(!first.isTerminal)
    await gate.release()
    await entry.stop()
    await app.stop()
}
