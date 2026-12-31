import Hajime
import Observation
import Testing

struct Root: Resident {}
struct Session: Resident {}
struct Workspace: Resident, Identifiable { let id: Int }

@MainActor final class Log {
    var entries: [Int] = []
}

private struct Cleanup: Resident {
    let id: Int
    let log: Log
    @MainActor func onStop(_ outcome: Outcome) async {
        log.entries.append(id)
    }
}

@Test @MainActor func childFirstAndClosedParent() async {
    let root = Hajime.start(Root())
    let log = Log()
    let parent = root.spawn(Cleanup(id: 1, log: log))
    let child = parent.spawn(Cleanup(id: 2, log: log))
    await root.stop()
    #expect(log.entries == [2, 1])
    #expect(child.isTerminal)
    guard case .cancelled(.parentStopped) = child.state else {
        Issue.record("lost cause")
        return
    }
    let rejected = root.spawn(Session())
    #expect(rejected.isTerminal)
    #expect(root[current: Session.self] == nil)
    await #expect(throws: CancellationReason.parentStopped) { _ = try await root[ready: Session.self] }
}

@Test @MainActor func replacementIsLocalToTheDirectParentAndIgnoresBusinessIDs() async throws {
    let root = Hajime.start(Root())
    let session = root.spawn(Session())
    let first = root.spawn(Workspace(id: 1))
    let nested = session.spawn(Workspace(id: 1))
    let next = root.spawn(Workspace(id: 2))

    #expect(root[current: Workspace.self] === next)
    #expect(session[current: Workspace.self] === nested)
    #expect(try await root[ready: Session.self] === session)
    await #expect(throws: CancellationReason.replaced) { try await first.ready() }
    #expect(try await root[ready: Workspace.self] === next)
    #expect(try await session[ready: Workspace.self] === nested)
    #expect(first.isTerminal)
    await root.stop()
}

@Test @MainActor func startingTheSameRootTwiceCreatesIndependentTrees() async throws {
    let first = Hajime.start(Root())
    let second = Hajime.start(Root())
    let a = first.spawn(Session())
    let b = second.spawn(Session())
    try await a.ready()
    try await b.ready()
    #expect(first[current: Session.self] === a)
    #expect(second[current: Session.self] === b)
    await first.stop()
    #expect(a.isTerminal)
    #expect(b.isReady)
    #expect(second[current: Session.self] === b)
    await second.stop()
}

@Test @MainActor func finiteChildReplacesItsPredecessorBeforeRunningAnySteps() async throws {
    struct Refresh: Ephemeral {
        let attempt: Int
        let log: Log
        var steps: Steps<Int> {
            Step("refresh") { @MainActor in
                log.entries.append(attempt)
                return attempt
            }
        }
        @MainActor func onStop(_ outcome: Outcome) async { log.entries.append(-attempt) }
    }

    let app = Hajime.start(Root())
    let log = Log()
    let first = app.spawn(Refresh(attempt: 1, log: log))
    let next = app.spawn(Refresh(attempt: 2, log: log))
    #expect(app[current: Refresh.self] === next)
    await #expect(throws: CancellationReason.replaced) { try await first.value }
    #expect(try await next.value == 2)
    #expect(log.entries == [-1, 2, -2])
    #expect(next.isTerminal)
    #expect(app[current: Refresh.self] == nil)
    await app.stop()
}

@Test @MainActor func currentTracksRegistrationReplacementAndStop() async throws {
    let root = Hajime.start(Root())
    let log = Log()
    func observeNextChange() {
        withObservationTracking {
            _ = root[current: Workspace.self]
        } onChange: {
            MainActor.assumeIsolated {
                log.entries.append(root[current: Workspace.self]?.definition.id ?? 0)
            }
        }
    }

    #expect(root[current: Workspace.self] == nil)
    observeNextChange()
    let first = root.spawn(Workspace(id: 1))
    #expect(root[current: Workspace.self] === first)
    observeNextChange()
    let second = root.spawn(Workspace(id: 2))
    #expect(root[current: Workspace.self] === second)
    #expect(!second.isReady)
    try await second.ready()
    observeNextChange()
    await second.stop()
    #expect(root[current: Workspace.self] == nil)
    #expect(log.entries == [1, 2, 0])
    await root.stop()
}

@Test @MainActor func observerSeesReplacementAndCanReplaceAgain() async throws {
    let app = Hajime.start(Root())
    let original = app.spawn(Session())
    withObservationTracking {
        _ = original.state
    } onChange: {
        MainActor.assumeIsolated {
            #expect(original.outcome != nil)
            #expect(app[current: Session.self] !== original)
            app.spawn(Session())
        }
    }
    let between = app.spawn(Session())
    await #expect(throws: CancellationReason.replaced) { try await between.ready() }
    let latest = try await app[ready: Session.self, timeout: .seconds(2)]
    #expect(latest !== between && latest !== original)
    await app.stop()
    #expect(between.isTerminal)
    #expect(original.isTerminal)
}

actor Gate {
    private var open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func release() {
        open = true
        let readers = waiting
        waiting = []
        for reader in readers { reader.resume() }
    }
}

@Test @MainActor func rapidReplacementJoinsPriorCleanup() async {
    struct Item: Resident {
        let index: Int
        let gate: Gate
        let log: Log
        @MainActor func onStop(_ outcome: Outcome) async {
            if index == 0 { await gate.wait() }
            log.entries.append(index)
        }
    }
    let app = Hajime.start(Root())
    let gate = Gate()
    let log = Log()
    let items = (0..<20).map { app.spawn(Item(index: $0, gate: gate, log: log)) }
    await Task.yield()
    #expect(log.entries.isEmpty)
    await gate.release()
    await app.stop()
    #expect(items.allSatisfy { $0.isTerminal })
    #expect(log.entries == Array(0..<20))
}

@Test @MainActor func spawningTheSameClassDefinitionStillReplacesByType() async throws {
    final class Service: Resident {}
    let app = Hajime.start(Root())
    let instance = Service()
    let first = app.spawn(instance)
    try await first.ready()
    let current = app.spawn(instance)
    #expect(app[current: Service.self] === current)
    #expect(current !== first)
    await #expect(throws: CancellationReason.replaced) { try await first.ready() }
    try await current.ready()
    #expect(first.isTerminal)
    await app.stop()
}
