import Hajime
import Observation
import Testing

private struct Ask: Request { typealias Answer = Int }
private struct Missing: Request {}
private struct Prompt: Request {}

@MainActor private final class UI {
    var pending: PendingRequest<Prompt>?
    var stopped: Outcome?
}

private struct Host: Resident {
    let ui: UI
    var requests: Requests {
        .handle(Prompt.self) { @MainActor request in
            ui.pending = request
            request.onStop { @MainActor outcome in ui.stopped = outcome }
        }
        .handle(Ask.self) { _, pending in
            pending.finish(with: .success(1))
        }
    }
}

@Test @MainActor func nearestRegistrationAndEarlyAnswers() async throws {
    struct Child: Resident {
        var requests: Requests {
            .handle(Ask.self) { pending in
                #expect(pending.finish(with: .success(2)))
                #expect(!pending.finish(with: .success(3)))
            }
            .handle(Prompt.self) { request in
                request.finish()
                throw Problem.offline
            }
        }
    }
    let app = Hajime.start(Host(ui: UI()))
    let child = app.spawn(Child())
    #expect(try await app.request(Ask()) == 1)
    #expect(try await child.request(Ask()) == 2)
    await #expect(throws: Problem.offline) { try await child.request(Prompt()) }
    await #expect(throws: RequestError.unhandled) { try await child.request(Missing()) }
    await app.stop()
}

@Test @MainActor func replacedRequesterJoinsDismissalAndRejectsLateReply() async throws {
    let ui = UI()
    let app = Hajime.start(Host(ui: ui))
    let session = app.spawn(Session())
    let reader = Task { try await session.request(Prompt()) }
    try await until { ui.pending != nil }
    app.spawn(Session())
    #expect(ui.pending?.finish() == false)
    await #expect(throws: CancellationReason.replaced) { try await reader.value }
    guard case .cancelled(.replaced) = ui.stopped else {
        Issue.record("missing cancellation")
        return
    }
    #expect(ui.pending?.finish() == false)
    await app.stop()
}

@Test @MainActor func abandonedRequestAndTimeout() async throws {
    struct Abandon: Resident { var requests: Requests { .handle(Prompt.self) { _ in } } }
    let app = Hajime.start(Abandon())
    await #expect(throws: RequestError.abandoned) { try await app.request(Prompt(), timeout: .seconds(1)) }
    let host = app.spawn(Host(ui: UI()))
    await #expect(throws: Timeout.self) { try await host.request(Prompt(), timeout: .milliseconds(20)) }
    #expect(host.definition.ui.pending?.finish() == false)
    await app.stop()
}

@Test @MainActor func requestCannotWaitOnItsOwnStartup() async throws {
    struct Start: Resident {
        var steps: Startup {
            Step("request") { app in try await app.request(Prompt(), timeout: .seconds(1)) }
        }
        var requests: Requests {
            .handle(Prompt.self) { app, pending in
                try await app.ready()
                pending.finish()
            }
        }
    }
    let app = Hajime.start(Start())
    await #expect(throws: DependencyCycle.self) { try await app.ready(timeout: .seconds(2)) }
    await app.stop()
}

private struct Listener: Resident, Swappable {
    let log: Log
    let gate: Gate
    var steps: Startup { Step("hold") { await gate.wait() } }
    var events: Events {
        .on(Int.self) { n in
            log.entries.append(n)
            return .handled
        }
    }
}

@Test @MainActor func coldAdmissionAndReentrantFIFO() async throws {
    struct App: Resident {
        let gate: Gate
        let log: Log
        var steps: Startup {
            Step("mount") { @MainActor app in app.spawn(Listener(log: log, gate: gate)) }
        }
    }
    let log = Log()
    let gate = Gate()
    let app = Hajime.start(App(gate: gate, log: log))
    app.send(1)
    app.send(2)
    try await app.ready()
    #expect(log.entries.isEmpty)
    app.send(3)
    await gate.release()
    try await app.ready(Listener.self)
    #expect(log.entries == [1, 2, 3])
    await app.stop()
}

@Test @MainActor func activeInterceptionDuringStartupIsNotReplayed() async throws {
    struct Interceptor: Ephemeral {
        let log: Log
        var steps: Steps<Void, Int> {
            Awaiting { value in
                log.entries.append(-value)
                return value == 2 ? .handled(()) : .pass
            } then: { _ in
                Step("done") {}
            }
        }
    }
    let log = Log()
    let gate = Gate()
    let app = Hajime.start(Listener(log: log, gate: gate))
    app.spawn(Interceptor(log: log))
    app.send(1)
    app.send(2)
    #expect(log.entries == [-1, -2])
    await gate.release()
    try await app.ready()
    #expect(log.entries == [-1, -2, 1])
    await app.stop()
}

@Test @MainActor func cancellationCanInterruptInitiation() async throws {
    struct Present: Resident {
        let gate: Gate
        let ui: UI
        var requests: Requests {
            .handle(Prompt.self) { @MainActor pending in
                ui.pending = pending
                pending.onStop { _ in await gate.release() }
                await gate.wait()
            }
        }
    }
    let root = Hajime.start(Present(gate: Gate(), ui: UI()))
    let t = Task { try await root.request(Prompt()) }
    try await until { root.definition.ui.pending != nil }
    t.cancel()
    await #expect(throws: CancellationReason.reader) { try await t.value }
    await root.stop()
}

@Test @MainActor func reentrantSendsAndStableSnapshot() async throws {
    @MainActor final class Store {
        var send: ((Int) -> Void)?
        var events: [Int] = []
    }
    struct App: Resident {
        let store: Store
        var events: Events {
            .on(Int.self) { value in
                store.events.append(value)
                if value == 1 { store.send?(3) }
                return .handled
            }
        }
    }
    let store = Store()
    let app = Hajime.start(App(store: store))
    store.send = { [weak app] in app?.send($0) }
    app.send(1)
    app.send(2)
    try await app.ready()
    #expect(store.events == [1, 2, 3])
    let gate = Gate()
    let log = Log()
    let listener = app.spawn(Listener(log: log, gate: gate))
    app.send(4)
    app.spawn(listener.definition)
    #expect(store.events.last == 4)
    await gate.release()
    try await app.ready(Listener.self)
    #expect(log.entries.isEmpty)
    await app.stop()
}

@Test @MainActor func childDrainsQueuedEventsBeforeReentrantParentSend() async throws {
    struct Root: Resident {}
    struct Sink: Resident {
        let root: Execution<Root>
        let log: Log
        var events: Events {
            .on(Int.self) { value in
                log.entries.append(value)
                if value == 1 { root.send(3) }
                return .handled
            }
        }
    }
    let root = Hajime.start(Root())
    try await root.ready()
    let log = Log()
    let child = root.spawn(Sink(root: root, log: log))
    root.send(1)
    root.send(2)
    try await child.ready()
    #expect(log.entries == [1, 2, 3])
    await root.stop()
}

@Test @MainActor func cancellationBeforeCleanupRegistrationStillJoinsCleanup() async throws {
    struct Provider: Resident {
        let ui: UI
        let gate: Gate
        var requests: Requests {
            .handle(Prompt.self) { @MainActor owner, pending in
                ui.pending = pending
                do { try await Task.sleep(for: .seconds(20)) } catch {
                    pending.onStop { @MainActor outcome in
                        await gate.wait()
                        await owner.stop()
                        ui.stopped = outcome
                    }
                    throw error
                }
            }
        }
    }
    let ui = UI()
    let app = Hajime.start(Provider(ui: ui, gate: Gate()))
    let caller = Task { try await app.request(Prompt()) }
    try await until { ui.pending != nil }
    caller.cancel()
    #expect(ui.pending?.finish() == false)
    await app.definition.gate.release()
    try await until { ui.stopped != nil }
    await #expect(throws: CancellationReason.reader) { try await caller.value }
    guard case .cancelled(.reader) = ui.stopped else {
        Issue.record("Cleanup was lost")
        return
    }
    await app.stop()
}

@Test @MainActor func overlappingEventWorkIsOwnedAndPassWaitsForCompletion() async throws {
    struct Sink: Resident {
        let log: Log
        var events: Events {
            .on(Int.self) { value in
                log.entries.append(value)
                return .handled
            }
        }
    }
    struct Forward: Resident {
        let gate: Gate
        let log: Log
        var events: Events {
            .on(Int.self) { value in
                .pass { @MainActor _ in
                    log.entries.append(value)
                    if value != 2 { await gate.wait() }
                }
            }
        }
    }
    let app = Hajime.start(Sink(log: Log()))
    let child = app.spawn(Forward(gate: Gate(), log: Log()))
    try await app.ready()
    try await child.ready()
    app.send(1)
    app.send(2)
    try await until { child.definition.log.entries.count == 2 && app.definition.log.entries == [2] }
    await child.definition.gate.release()
    try await until { app.definition.log.entries == [2, 1] }
    let next = app.spawn(Forward(gate: Gate(), log: Log()))
    try await next.ready()
    app.send(3)
    try await until { next.definition.log.entries == [3] }
    let stop = Task { await next.stop() }
    try await until { next.outcome != nil }
    #expect(!next.isTerminal)
    await next.definition.gate.release()
    await stop.value
    #expect(app.definition.log.entries == [2, 1])
    await app.stop()
}

@Test @MainActor func queuedRequestsCanExpireOrBeCancelledBeforePreviousCleanupEnds() async throws {
    final class Payload: Sendable {}
    @MainActor final class Probe { weak var payload: Payload? }
    struct Queued: Request { let payload: Payload }

    struct Provider: Resident, Swappable {
        let gate: Gate
        let log: Log

        var requests: Requests {
            .handle(Prompt.self) { @MainActor pending in
                log.entries.append(1)
                pending.finish()
            }
            .handle(Queued.self) { _ in
                Issue.record("A cancelled request reached its handler")
            }
        }
        func onStop(_ outcome: Outcome) async { await gate.wait() }
    }
    let app = Hajime.start(Root())
    let gate = Gate()
    let log = Log()
    let first = app.spawn(Provider(gate: gate, log: log))
    try await first.ready()
    let next = app.spawn(first.definition)
    let expired = Task {
        await #expect(throws: Timeout.self) {
            try await next.request(Prompt(), timeout: .milliseconds(20))
        }
        log.entries.append(2)
    }
    let probe = Probe()
    let cancelled = Task {
        let payload = Payload()
        probe.payload = payload
        await #expect(throws: CancellationReason.reader) {
            try await next.request(Queued(payload: payload))
        }
        log.entries.append(3)
    }
    try await until { log.entries.contains(2) && probe.payload != nil }
    cancelled.cancel()
    await cancelled.value
    #expect(probe.payload == nil)
    #expect(!first.isTerminal)
    await gate.release()
    try await next.ready()
    await expired.value
    #expect(log.entries == [2, 3])
    try await next.request(Prompt())
    #expect(log.entries == [2, 3, 1])
    await app.stop()
}

@Test @MainActor func readyObserverCannotOvertakeQueuedEventsAtHandlerlessRoot() async throws {
    struct Sink: Resident {
        let log: Log
        var events: Events {
            .on(Int.self) { value in log.entries.append(value); return .handled }
        }
    }
    struct Parent: Resident {
        let gate: Gate
        var steps: Startup { Step("hold") { await gate.wait() } }
    }
    let app = Hajime.start(Parent(gate: Gate()))
    let log = Log()
    try await app.spawn(Sink(log: log)).ready()
    app.send(1)
    withObservationTracking {
        _ = app.isReady
    } onChange: {
        MainActor.assumeIsolated { app.send(2) }
    }
    await app.definition.gate.release()
    try await app.ready()
    #expect(log.entries == [1, 2])
    await app.stop()
}

@Test @MainActor func requestHandlerMayStopItsOwnExecutionFromAnotherStartup() async throws {
    struct Service: Resident {
        var requests: Requests {
            .handle(Prompt.self) { owner, _ in await owner.stop() }
        }
    }
    struct Client: Resident {
        let service: Execution<Service>
        var steps: Startup {
            Step("prompt") {
                _ = await #expect(throws: CancellationReason.explicit) { try await service.request(Prompt()) }
            }
        }
    }
    let app = Hajime.start(Root())
    let service = app.spawn(Service())
    let client = app.spawn(Client(service: service))
    try await client.ready(timeout: .seconds(2))
    try await until { service.isTerminal }
    await app.stop()
}

@Test @MainActor func timeoutWithdrawsReplyBeforeInterruptingProvider() async throws {
    struct Provider: Resident {
        var requests: Requests {
            .handle(Prompt.self) { pending in
                try await withTaskCancellationHandler {
                    try await Task.sleep(for: .seconds(30))
                } onCancel: {
                    #expect(!pending.finish())
                }
            }
        }
    }
    let app = Hajime.start(Provider())
    await #expect(throws: Timeout.self) { try await app.request(Prompt(), timeout: .milliseconds(50)) }
    await app.stop()
}

@Test @MainActor func cancellationWithdrawsBufferedAnswerWhileInitiationIsStillRunning() async throws {
    struct Provider: Resident {
        let ui: UI
        let gate: Gate
        var requests: Requests {
            .handle(Prompt.self) { @MainActor request in
                #expect(request.finish())
                ui.pending = request
                request.onStop { @MainActor outcome in
                    ui.stopped = outcome
                    await gate.release()
                }
                await gate.wait()
            }
        }
    }
    let ui = UI()
    let app = Hajime.start(Provider(ui: ui, gate: Gate()))
    let caller = Task { try await app.request(Prompt(), timeout: .seconds(2)) }
    try await until { ui.pending != nil }
    caller.cancel()
    await #expect(throws: CancellationReason.reader) { try await caller.value }
    guard case .cancelled(.reader) = ui.stopped else {
        Issue.record("The early answer must remain provisional until the handler returns")
        return
    }
    #expect(ui.pending?.finish() == false)
    await app.stop()
}

@Test @MainActor func concurrentSDKCallbacksReserveExactlyOneAnswer() async throws {
    struct Provider: Resident {
        var requests: Requests {
            .handle(Ask.self) { request in
                let winners = await withTaskGroup(of: Bool.self) { group in
                    for value in 0..<32 {
                        group.addTask { request.finish(with: .success(value)) }
                    }
                    return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
                }
                #expect(winners == 1)
            }
        }
    }
    let app = Hajime.start(Provider())
    let answer = try await app.request(Ask(), timeout: .seconds(2))
    #expect((0..<32).contains(answer))
    await app.stop()
}

@Test(arguments: [CancellationReason.reader, .replaced])
@MainActor func firstRequestWithdrawalWinsDuringReplacement(_ first: CancellationReason) async throws {
    let ui = UI()
    let app = Hajime.start(Host(ui: ui))
    let session = app.spawn(Session())
    let call = Task { try await session.request(Prompt()) }
    try await until { ui.pending != nil }
    if first == .reader { call.cancel() }
    app.spawn(Session())
    call.cancel()
    #expect(ui.pending?.finish() == false)
    await #expect(throws: first) { try await call.value }
    guard case .cancelled(let reason) = ui.stopped else {
        Issue.record("Missing cancellation cleanup")
        return
    }
    #expect(reason == first)
    await app.stop()
}

@Test @MainActor func lateRequestCleanupUnblocksSetupBeforeReturning() async throws {
    struct Provider: Resident {
        let ui: UI
        let unblock, dismiss: Gate
        var requests: Requests {
            .handle(Prompt.self) { @MainActor pending in
                ui.pending = pending
                do { try await Task.sleep(for: .seconds(30)) } catch {
                    pending.onStop { @MainActor outcome in
                        #expect(!Task.isCancelled)
                        await unblock.release()
                        await dismiss.wait()
                        ui.stopped = outcome
                    }
                    await unblock.wait()
                }
            }
        }
    }
    let ui = UI()
    let app = Hajime.start(Provider(ui: ui, unblock: Gate(), dismiss: Gate()))
    let call = Task {
        defer { #expect(ui.stopped != nil) }
        try await app.request(Prompt())
    }
    try await until { ui.pending != nil }
    call.cancel()
    await app.definition.unblock.wait()
    #expect(ui.stopped == nil)
    await app.definition.dismiss.release()
    await #expect(throws: CancellationReason.reader) { try await call.value }
    await app.stop()
}

@Test @MainActor func concurrentRequestsToTheSameProviderHaveIndependentLifetimes() async throws {
    struct Quote: Request {
        typealias Answer = Int
        let id: Int
    }
    @MainActor final class Quotes {
        var pending: [Int: PendingRequest<Quote>] = [:]
    }
    struct Provider: Resident {
        let quotes: Quotes
        var requests: Requests {
            .handle(Quote.self) { @MainActor pending in
                quotes.pending[pending.input.id] = pending
            }
        }
    }

    let quotes = Quotes()
    let app = Hajime.start(Provider(quotes: quotes))
    let session = app.spawn(Session())
    let first = Task { try await session.request(Quote(id: 1)) }
    let second = Task { try await session.request(Quote(id: 2)) }
    try await until { quotes.pending.count == 2 }
    first.cancel()
    await #expect(throws: CancellationReason.reader) { try await first.value }
    #expect(quotes.pending[1]?.finish(with: .success(100)) == false)
    #expect(quotes.pending[2]?.finish(with: .success(200)) == true)
    #expect(try await second.value == 200)
    await app.stop()
}
