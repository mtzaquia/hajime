import Hajime
import Observation
import Testing

private struct Locked: Resident {
    let gate: Gate
    var steps: Startup { Step("lock") { await gate.wait() } }
}

@Test @MainActor func readinessFollowsOnlyTheLatestChild() async throws {
    let app = Hajime.start(Root())
    let gate = Gate()
    let entered = Log()
    let reader = Task {
        entered.entries.append(1)
        return try await app[ready: Locked.self, timeout: .seconds(2)]
    }
    try await until { !entered.entries.isEmpty }
    let old = app.spawn(Locked(gate: gate))
    let latest = app.spawn(Locked(gate: gate))
    await #expect(throws: CancellationReason.replaced) { try await old.ready() }
    await #expect(throws: Timeout.self) { _ = try await app[ready: Locked.self, timeout: .zero] }
    await gate.release()
    let received = try await reader.value
    #expect(received === latest)
    #expect(try await app[ready: Locked.self, timeout: .zero] === latest)
    await app.stop()
}

@Test @MainActor func availabilitySurvivesFailureAndExplicitStopWithoutRetrying() async throws {
    struct Run: Resident {
        let fails: Bool
        var steps: Startup {
            Step("launch") { if fails { throw Problem.offline } }
        }
    }

    let app = Hajime.start(Root())
    let entered = Log()
    func reader() -> Task<Execution<Run>, any Error> {
        Task { @MainActor in
            entered.entries.append(1)
            return try await app[ready: Run.self, timeout: .seconds(2)]
        }
    }
    let beforeCreation = reader()
    try await until { entered.entries.count == 1 }
    let failed = app.spawn(Run(fails: true))
    await #expect(throws: Problem.offline) { try await failed.ready() }
    try await until { failed.isTerminal }
    #expect(app[current: Run.self] == nil)
    await #expect(throws: Timeout.self) { _ = try await app[ready: Run.self, timeout: .zero] }

    let afterFailure = reader()
    try await until { entered.entries.count == 2 }
    let stopped = app.spawn(Run(fails: false))
    await stopped.stop()
    await #expect(throws: CancellationReason.explicit) { try await stopped.ready() }
    let retry = app.spawn(Run(fails: false))
    #expect(try await beforeCreation.value === retry)
    #expect(try await afterFailure.value === retry)
    #expect(retry.isReady)
    await app.stop()
}

@Test @MainActor func relockingWhileWaitingForAnotherRootRequiresTheNewRun() async throws {
    let entry = Hajime.start(Root())
    let app = Hajime.start(Root())
    let first = entry.spawn(Locked(gate: Gate()))
    await first.definition.gate.release()
    try await first.ready()
    let entered = Log()
    let delivery = Task { @MainActor in
        entered.entries.append(1)
        return try await Hajime.ready(
            entry[ready: Locked.self],
            app[ready: Session.self],
            timeout: .seconds(2)
        )
    }

    try await until { entered.entries == [1] }
    let next = entry.spawn(Locked(gate: Gate()))
    let session = app.spawn(Session())
    try await session.ready()
    await next.definition.gate.release()
    let (run, active) = try await delivery.value
    #expect(run === next)
    #expect(active === session)
    await entry.stop()
    await app.stop()
}

@Test @MainActor func groupedWaitReleasesStoppedChildrenWhileAnotherChildIsMissing() async throws {
    let app = Hajime.start(Root())
    weak var previous: Execution<Session>?
    do {
        let session = app.spawn(Session())
        try await session.ready()
        previous = session
    }
    let entered = Log()
    let reader = Task { @MainActor in
        entered.entries.append(1)
        return try await Hajime.ready(
            app[ready: Session.self], app[ready: Workspace.self], timeout: .seconds(2)
        )
    }
    try await until { !entered.entries.isEmpty }
    await app[current: Session.self]?.stop()
    #expect(previous == nil)
    let retry = app.spawn(Session())
    app.spawn(Workspace(id: 1))
    let (active, _) = try await reader.value
    #expect(active === retry)
    await app.stop()
}

@Test @MainActor func groupedWaitHandlesSiblingsAndDuplicateLookups() async throws {
    let app = Hajime.start(Root())
    let entered = Log()
    let waiting = Task { @MainActor in
        entered.entries.append(1)
        return try await Hajime.ready(
            app[ready: Session.self], app[ready: Workspace.self], app[ready: Session.self],
            timeout: .seconds(2)
        )
    }
    try await until { !entered.entries.isEmpty }
    let session = app.spawn(Session())
    let workspace = app.spawn(Workspace(id: 1))
    let (a, b, c) = try await waiting.value
    #expect(a === session && b === workspace && c === session)
    let (first, second, again) = try await Hajime.ready(
        app[ready: Session.self],
        app[ready: Workspace.self],
        app[ready: Session.self],
        timeout: .zero
    )
    #expect(first === session && second === workspace && again === session)
    await app.stop()
}

@Test @MainActor func cancellingOrExpiringAGroupOnlyRemovesThatReader() async throws {
    let app = Hajime.start(Root())
    let entered = Log()
    func reader() -> Task<(Execution<Session>, Execution<Workspace>), any Error> {
        Task { @MainActor in
            entered.entries.append(1)
            return try await Hajime.ready(
                app[ready: Session.self], app[ready: Workspace.self], timeout: .seconds(2)
            )
        }
    }
    let cancelled = reader()
    let survivor = reader()
    try await until { entered.entries.count == 2 }
    cancelled.cancel()
    await #expect(throws: CancellationReason.reader) { _ = try await cancelled.value }
    await #expect(throws: Timeout.self) {
        _ = try await Hajime.ready(
            app[ready: Session.self], app[ready: Workspace.self], timeout: .milliseconds(5)
        )
    }
    let session = app.spawn(Session())
    let workspace = app.spawn(Workspace(id: 1))
    let (a, b) = try await survivor.value
    #expect(a === session && b === workspace)
    await app.stop()
}

@Test @MainActor func timingOutOrCancellingALookupLeavesOtherReadersWaiting() async throws {
    let app = Hajime.start(Root())
    let entered = Log()
    let cancelled = Task {
        entered.entries.append(1)
        return try await app[ready: Session.self]
    }
    let surviving = Task {
        entered.entries.append(2)
        return try await app[ready: Session.self, timeout: .seconds(2)]
    }
    try await until { entered.entries.count == 2 }
    cancelled.cancel()
    await #expect(throws: CancellationReason.reader) { try await cancelled.value }
    await #expect(throws: Timeout.self) { _ = try await app[ready: Session.self, timeout: .milliseconds(5)] }
    let session = app.spawn(Session())
    #expect(try await surviving.value === session)
    await app.stop()
}

@Test @MainActor func cancellingAReaderDoesNotCancelOtherWaiters() async throws {
    struct Work: Ephemeral {
        let gate: Gate
        var steps: Steps<Int> {
            Step("compute") {
                await gate.wait()
                return 42
            }
        }
    }
    let app = Hajime.start(Root())
    let work = app.spawn(Work(gate: Gate()))
    let cancelled = Task { try await work.value }
    let surviving = Task { try await work.value }
    await Task.yield()
    cancelled.cancel()
    await #expect(throws: CancellationReason.reader) { try await cancelled.value }
    await work.definition.gate.release()
    #expect(try await surviving.value == 42)
    #expect(work.isTerminal)
    #expect(try await work.value == 42)
    await app.stop()
}

@Test @MainActor func selfWaitAndEscapedTask() async throws {
    struct SelfWait: Resident {
        let log: Log
        var steps: Startup {
            Step("check") { @MainActor app in
                await #expect(throws: DependencyCycle.self) { try await app.ready() }
                async let check: Void = app.ready()
                do {
                    try await check
                    Issue.record("structured wait succeeded")
                } catch is DependencyCycle {}
                Task { @MainActor in
                    while !app.isReady { await Task.yield() }
                    do { try await app.ready() } catch { Issue.record(error) }
                    log.entries.append(1)
                }
            }
        }
    }
    let log = Log()
    let app = Hajime.start(SelfWait(log: log))
    try await app.ready(timeout: .seconds(2))
    try await until { !log.entries.isEmpty }
    await app.stop()
}

@Test @MainActor func startupProgressObservesStepEntryAndCompletion() async throws {
    let app = Hajime.start(Locked(gate: Gate()))
    let changes = Log()
    func observeNextChange() {
        withObservationTracking {
            _ = app.startupProgress
        } onChange: {
            MainActor.assumeIsolated {
                let active = app.startupProgress.filter { !$0.phase.isTerminal }
                changes.entries.append(active.count)
            }
        }
    }

    #expect(app.startupProgress.isEmpty)
    withObservationTracking {
        _ = app.stepCount
    } onChange: {
        Issue.record("Step phases should not invalidate the declaration count")
    }
    observeNextChange()
    try await until { !app.startupProgress.isEmpty }
    let running = try #require(app.startupProgress.first)
    #expect(running.name == "lock")
    #expect(changes.entries == [1])
    #expect(!app.isReady)

    observeNextChange()
    await app.definition.gate.release()
    try await app.ready()
    #expect(changes.entries == [1, 0])
    #expect(app.startupProgress.map(\.id) == [running.id])
    guard case .running = running.phase, case .succeeded = app.startupProgress.first?.phase else {
        Issue.record("Expected independent running and completed snapshots")
        return
    }
    await app.stop()
}

@Test @MainActor func progressReplayAndStateStream() async throws {
    struct Trace: Resident {
        var steps: Startup {
            Step("same") {}.when { false }
            Step("same") {}
            Background { Step("late") { throw Problem.offline } }
        }
    }
    let app = Hajime.start(Trace())
    let states = app.stateUpdates
    #expect(app.stepCount == 3)
    try await app.ready()
    for await step in app.progress where step.isNonFatalFailure { break }
    await app.stop()
    var terminal: [StepProgress] = []
    for await step in app.progress { terminal.append(step) }
    #expect(terminal.count == 3)
    #expect(Set(terminal.map(\.id)).count == 3)
    #expect(terminal.allSatisfy { $0.phase.isTerminal })
    #expect(terminal.last?.isNonFatalFailure == true)
    let snapshot = app.startupProgress
    #expect(snapshot.map(\.id) == terminal.map(\.id))
    #expect(snapshot.map(\.name) == ["same", "same", "late"])
    #expect(snapshot.last?.isNonFatalFailure == true)
    guard case .skipped = snapshot.first?.phase else {
        Issue.record("Missing skipped step")
        return
    }
    var seen: [ResidentState] = []
    for await state in states { seen.append(state) }
    #expect(seen.count == 4)
}

@Test @MainActor func waiterRechecksAfterReadyNotification() async throws {
    let app = Hajime.start(Root())
    let entered = Log()
    let request = Task {
        entered.entries.append(1)
        return try await app[ready: Session.self, timeout: .seconds(2)]
    }
    try await until { !entered.entries.isEmpty }
    let first = app.spawn(Session())
    withObservationTracking {
        _ = first.isReady
    } onChange: {
        MainActor.assumeIsolated { _ = app.spawn(Session()) }
    }
    let current = try await request.value
    #expect(current !== first)
    #expect(try await app[ready: Session.self, timeout: .zero] === current)
    await app.stop()
}

@Test @MainActor func startupCannotWaitForItselfThroughItsParent() async throws {
    struct Service: Resident {
        let parent: Execution<Root>
        var steps: Startup {
            Step("loop") {
                _ = try await Hajime.ready(
                    parent[ready: Session.self], parent[ready: Self.self], timeout: .seconds(2)
                )
            }
        }
    }

    let root = Hajime.start(Root())
    let service = root.spawn(Service(parent: root))
    await #expect(throws: DependencyCycle.self) { try await service.ready() }
    await root.stop()
}

@Test @MainActor func ownValueFailsImmediatelyDuringStartup() async throws {
    struct Work: Ephemeral {
        var steps: Steps<Int> {
            Step("loop") { work in try await work.value }
        }
    }
    let root = Hajime.start(Root())
    let work = root.spawn(Work())
    try await until { work.isTerminal }
    await #expect(throws: DependencyCycle.self) { try await work.value }
    await root.stop()
}

@Test @MainActor func cleanupCannotWaitForWorkQueuedBehindIt() async throws {
    struct Prompt: Request {}
    struct Service: Resident {
        let parent: Execution<Root>
        let log: Log

        var requests: Requests {
            .handle(Prompt.self) { _ in Issue.record("Blocked request reached its handler") }
        }

        @MainActor func onStop(_ outcome: Outcome) async {
            guard case .cancelled(.replaced) = outcome, let next = parent[current: Self.self] else { return }
            await #expect(throws: DependencyCycle.self) {
                _ = try await parent[ready: Self.self, timeout: .milliseconds(250)]
            }
            await #expect(throws: DependencyCycle.self) {
                try await next.request(Prompt(), timeout: .milliseconds(250))
            }
            log.entries.append(1)
        }
    }

    let app = Hajime.start(Root())
    let log = Log()
    let original = app.spawn(Service(parent: app, log: log))
    try await original.ready()
    let replacement = app.spawn(original.definition)
    try await replacement.ready(timeout: .seconds(2))
    #expect(log.entries == [1])
    await app.stop()
}

@Test @MainActor func cleanupCannotWaitForItsOwnTypeBeforeReplacement() async throws {
    struct Service: Resident {
        let parent: Execution<Root>
        func onStop(_ outcome: Outcome) async {
            await #expect(throws: DependencyCycle.self) {
                _ = try await parent[ready: Self.self, timeout: .milliseconds(250)]
            }
        }
    }
    let app = Hajime.start(Root())
    let service = app.spawn(Service(parent: app))
    try await service.ready()
    await service.stop()
    await app.stop()
}

@Test @MainActor func descendantCleanupCanStopALaterReplacementWithoutJoiningItself() async throws {
    struct Child: Resident {
        let root: Execution<Root>
        @MainActor func onStop(_ outcome: Outcome) async {
            guard let next = root[current: Session.self] else {
                Issue.record("Missing replacement")
                return
            }
            await next.stop()
            // The stopped replacement is still waiting for this cleanup.
            await #expect(throws: DependencyCycle.self) {
                _ = try await root[ready: Session.self, timeout: .milliseconds(250)]
            }
        }
    }
    let app = Hajime.start(Root())
    let first = app.spawn(Session())
    try await first.spawn(Child(root: app)).ready()
    let middle = app.spawn(Session())
    let last = app.spawn(Session())
    try await until { last.isTerminal }
    #expect(first.isTerminal && middle.isTerminal)
    await #expect(throws: CancellationReason.explicit) { try await last.ready() }
    await app.stop()
}

@Test @MainActor func cancelledReaderWinsOverConcurrentChildStop() async throws {
    let app = Hajime.start(Root())
    let child = app.spawn(Locked(gate: Gate()))
    let entered = Log()
    let reader = Task {
        entered.entries.append(1)
        return try await app[ready: Locked.self]
    }
    try await until { !entered.entries.isEmpty }
    let stop = Task {
        reader.cancel()
        await child.stop()
    }
    await #expect(throws: CancellationReason.reader) { try await reader.value }
    await child.definition.gate.release()
    await stop.value
    await app.stop()
}

@Test @MainActor func observingDescendantDuringParentReplacementReplaysStoppingOnce() async throws {
    @MainActor final class Snapshot {
        var stream: AsyncStream<ResidentState>?
    }
    let app = Hajime.start(Root())
    let session = app.spawn(Session())
    let child = session.spawn(Workspace(id: 1))
    let snapshot = Snapshot()
    withObservationTracking {
        _ = session.state
    } onChange: {
        MainActor.assumeIsolated { snapshot.stream = child.stateUpdates }
    }
    app.spawn(Session())
    let updates = try #require(snapshot.stream)
    var stopping = 0
    var ended = 0
    for await state in updates {
        switch state {
        case .stopping(.cancelled(.parentStopped)): stopping += 1
        case .cancelled(.parentStopped): ended += 1
        default: Issue.record("Unexpected child transition")
        }
    }
    #expect(stopping == 1)
    #expect(ended == 1)
    await app.stop()
}

@Test @MainActor func childCleanupCannotAwaitStoppingParentValue() async throws {
    struct Parent: Ephemeral {
        var steps: Steps<Int> {
            Step("install") { @MainActor parent in
                parent.spawn(Child(parent: parent))
                return 7
            }
        }
    }
    struct Child: Resident {
        let parent: Execution<Parent>
        func onStop(_ outcome: Outcome) async {
            await #expect(throws: DependencyCycle.self) { try await parent.value }
        }
    }
    let app = Hajime.start(Root())
    let work = app.spawn(Parent())
    try await until { work.isTerminal }
    #expect(try await work.value == 7)
    await app.stop()
}

@Test @MainActor func closingAnEphemeralReleasesChildLookupsBeforeValueReaders() async throws {
    struct Transfer: Ephemeral {
        let complete, cleanup: Gate
        var steps: Steps<Int> {
            Step("complete") {
                await complete.wait()
                return 42
            }
        }
        func onStop(_ outcome: Outcome) async { await cleanup.wait() }
    }

    let app = Hajime.start(Root())
    let transfer = app.spawn(Transfer(complete: Gate(), cleanup: Gate()))
    let log = Log()
    func lookup<C: Resident>(_ type: C.Type) -> Task<Void, any Error> {
        Task { @MainActor in
            log.entries.append(1)
            _ = try await transfer[ready: type, timeout: .seconds(2)]
        }
    }
    let lookups = [lookup(Workspace.self), lookup(Session.self), lookup(Root.self)]
    let reader = Task {
        log.entries.append(0)
        let result = try await transfer.value
        #expect(transfer.isTerminal)
        return result
    }
    try await until { log.entries.count == 4 }
    await transfer.definition.complete.release()
    for lookup in lookups {
        await #expect(throws: CancellationReason.parentStopped) { try await lookup.value }
    }
    #expect(!transfer.isTerminal)
    await transfer.definition.cleanup.release()
    #expect(try await reader.value == 42)
    await app.stop()
}
