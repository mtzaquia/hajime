import Hajime
import Observation
import Testing

struct Root: Resident {}
struct Session: Resident, Swappable {}
struct Workspace: Resident, Swappable { let id: Int }
struct Independent: Resident { let id = 42 }

@MainActor final class Log {
    var entries: [Int] = []
}

private struct Cleanup: Resident, Swappable {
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
    #expect(root[Session.self] == nil)
}

@Test @MainActor func identityIsLocal() async {
    let root = Hajime.start(Root())
    let first = root.spawn(Independent())
    let second = root.spawn(Independent())
    let a = first.spawn(Workspace(id: 1))
    let b = first.spawn(Workspace(id: 2))
    let c = second.spawn(Workspace(id: 1))
    let next = first.spawn(Workspace(id: 1))
    #expect(first[Workspace.self, id: 1] === next)
    #expect(first[Workspace.self, id: 2] === b)
    #expect(second[Workspace.self, id: 1] === c)
    await a.stop()
    guard case .cancelled(.replaced) = a.state else {
        Issue.record("lost replacement")
        return
    }
    await root.stop()
}

@Test @MainActor func observerSeesReplacementAndCanReplaceAgain() async {
    let app = Hajime.start(Root())
    let original = app.spawn(Session())
    withObservationTracking {
        _ = original.state
    } onChange: {
        MainActor.assumeIsolated {
            #expect(app[Session.self] !== original)
            app.spawn(Session())
        }
    }
    let between = app.spawn(Session())
    #expect(app[Session.self] !== between)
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
    struct Item: Resident, Swappable {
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
    final class Service: Resident, Swappable {}
    let app = Hajime.start(Root())
    let instance = Service()
    let first = app.spawn(instance)
    try await first.ready()
    let current = app.spawn(instance)
    #expect(app[Service.self] === current)
    #expect(current !== first)
    await #expect(throws: CancellationReason.replaced) { try await first.ready() }
    try await current.ready()
    #expect(first.isTerminal)
    await app.stop()
}
