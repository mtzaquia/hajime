import Hajime
import Testing

enum Problem: Error { case offline }

@MainActor func until(_ message: String = "condition", _ check: @MainActor () -> Bool) async throws {
    let deadline = TestDeadline(message)
    while !check() {
        try deadline.check()
        await Task.yield()
    }
}

private struct Work: Resident {
    let log: Log
    let gate: Gate
    let budget: Duration
    var steps: Startup {
        Step("skipped") { @MainActor in log.entries.append(-1) }.when { false }
        Parallel {
            Background(waitingUpTo: budget) {
                Step("cache") { @MainActor in
                    log.entries.append(0)
                    await gate.wait()
                    if Task.isCancelled { log.entries.append(3) }
                    throw Problem.offline
                }
            }
            Step("profile") { @MainActor in log.entries.append(1) }
        }
        Step("navigate") { @MainActor in log.entries.append(2) }
    }
}

@Test @MainActor func budgetExpiryDoesNotCancelWork() async throws {
    let log = Log()
    let gate = Gate()
    let root = Hajime.start(Work(log: log, gate: gate, budget: .milliseconds(20)))
    try await until { root.isReady && log.entries.count == 3 }
    #expect(log.entries.last == 2)
    #expect(!log.entries.contains(-1))
    let snapshot = root.startupProgress
    await gate.release()
    let cache = try #require(snapshot.first { $0.name == "cache" })
    try await until { root.startupProgress.contains { $0.id == cache.id && $0.isNonFatalFailure } }
    await root.stop()
    #expect(root.isTerminal)
    guard case .continuing = cache.phase else {
        Issue.record("Expected background work to continue after readiness")
        return
    }
}

@Test @MainActor func earlyFailureIsFatal() async throws {
    let log = Log()
    let gate = Gate()
    let root = Hajime.start(Work(log: log, gate: gate, budget: .seconds(10)))
    try await until { log.entries.count == 2 }
    #expect(!root.isReady)
    await gate.release()
    try await until { root.isTerminal }
    guard case .failed(let failure) = root.state else {
        Issue.record("missing error")
        return
    }
    #expect(failure.error as? Problem == .offline)
    #expect(!log.entries.contains(2))
}

@Test @MainActor func joinedReplacementAfterReadiness() async throws {
    let app = Hajime.start(Root())
    let log = Log()
    let gate = Gate()
    let first = app.spawn(Work(log: log, gate: gate, budget: .zero))
    try await until { first.isReady && log.entries.contains(0) }
    let ids = first.startupProgress.map(\.id)
    let second = app.spawn(first.definition)
    #expect(second.startupProgress.isEmpty)
    #expect(!first.isReady)
    #expect(!first.isTerminal)
    #expect(!second.isReady)
    await gate.release()
    try await until { second.isReady }
    #expect(first.isTerminal)
    #expect(first.startupProgress.map(\.id) == ids)
    #expect(first.startupProgress.allSatisfy { $0.phase.isTerminal })
    #expect(Set(ids).isDisjoint(with: second.startupProgress.map(\.id)))
    #expect(log.entries.contains(3))
    await app.stop()
}

@Test @MainActor func memberStopDoesNotJoinItself() async throws {
    struct Owner: Resident {
        var steps: Startup { Step("stop") { app in await app.stop() } }
    }
    let owner = Hajime.start(Owner())
    try await until { owner.isTerminal }
}

@Test @MainActor func cancellationDuringAConditionIsNotASkip() async throws {
    struct Conditional: Resident {
        let started: Gate
        var steps: Startup {
            Step("conditional") { _ = Issue.record("Cancelled step ran") }
                .when {
                    await started.release()
                    try? await Task.sleep(for: .seconds(30))
                    return false
                }
        }
    }
    let app = Hajime.start(Conditional(started: Gate()))
    await app.definition.started.wait()
    await app.stop()
    var steps = [StepProgress]()
    for await step in app.progress { steps.append(step) }
    let phase = try #require(steps.first).phase
    guard case .cancelled = phase else {
        Issue.record("Expected cancellation, got \(phase)")
        return
    }
}

@Test @MainActor func failedParallelBranchInterruptsBudget() async throws {
    struct Boot: Resident {
        let started, interrupted: Gate
        var steps: Startup {
            Parallel {
                Background(waitingUpTo: .seconds(60)) {
                    Step("cache") {
                        await started.release()
                        do { try await Task.sleep(for: .seconds(60)) } catch {
                            await interrupted.release()
                            throw error
                        }
                    }
                }
                Step("fail") {
                    await started.wait()
                    throw Problem.offline
                }
            }
        }
    }
    let boot = Hajime.start(Boot(started: Gate(), interrupted: Gate()))
    try await until { boot.isTerminal }
    guard case .failed = boot.state else {
        Issue.record("expected failure")
        return
    }
    await boot.definition.interrupted.wait()
}

@Test @MainActor func releasingRootCancelsSuspendedDescendants() async throws {
    struct Waiting: Ephemeral {
        var steps: Steps<Void, Int> { Awaiting { .handled($0) } then: { _ in Step("end") {} } }
    }
    var root: Execution<Root>? = Hajime.start(Root())
    let child = root!.spawn(Waiting())
    try await until { if case .awaiting = child.state { true } else { false } }
    root = nil
    try await until { child.isTerminal }
}

@Test(arguments: [TaskPriority.userInitiated, .background])
@MainActor func cancellationReachesStepsAcrossPriorities(_ priority: TaskPriority) async throws {
    struct Boot: Resident {
        let priority: TaskPriority
        let log: Log
        let gate: Gate

        var steps: Startup {
            Step("load", priority: priority) { @MainActor in
                log.entries.append(1)
                await gate.wait()
                #expect(Task.isCancelled)
                log.entries.append(2)
            }
            Step("after") { _ = Issue.record("Startup continued after cancellation") }
        }
    }

    let log = Log()
    let gate = Gate()
    let app = Hajime.start(Boot(priority: priority, log: log, gate: gate))
    try await until { log.entries == [1] }
    let stop = Task { await app.stop() }
    try await until { app.outcome != nil }
    #expect(!app.isTerminal)
    await gate.release()
    await stop.value
    #expect(log.entries == [1, 2])
    var cancelled: [String] = []
    for await step in app.progress {
        if case .cancelled = step.phase { cancelled.append(step.name) }
    }
    #expect(cancelled == ["load"])
}
