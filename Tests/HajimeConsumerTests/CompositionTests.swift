import Hajime
import Testing

private extension Cycle {
    @StepBuilder func record(_ number: Int, in log: Log) -> Steps<Void> {
        Step("record") { @MainActor in log.entries.append(number) }
        Step("owner") { @MainActor owner in log.entries.append(owner.stepCount) }
    }
}

@Test @MainActor func residentHelperDiscardsSpawnAndEphemeralPreservesItsResult() async throws {
    struct Launch: Resident {
        @StepBuilder var install: Steps<Void> {
            Step("session") { @MainActor app in app.spawn(Session()) }
        }
        var steps: Startup { install }
    }
    struct Identify: Ephemeral {
        @StepBuilder var find: Steps<Execution<Session>> {
            Step("identify") { @MainActor flow in flow.spawn(Session()) }
        }
        var steps: Steps<Execution<Session>> { find }
    }
    let app = Hajime.start(Launch())
    try await app.ready()
    let session = try await app[ready: Session.self, timeout: .seconds(2)]
    let child = try await app.spawn(Identify()).value
    #expect(child !== session)
    #expect(child.isTerminal)
    await app.stop()
}

@Test @MainActor func reusedStepsKeepOrderOwnerAndProgressIdentity() async throws {
    struct Launch: Resident {
        let log: Log
        @MainActor @StepBuilder var inputs: Steps<Void> {
            if log.entries.isEmpty { record(1, in: log) }
        }
        var steps: Startup {
            let shared = inputs
            shared
            Step("skip") {}.when { false }
            shared
        }
    }
    let log = Log()
    let app = Hajime.start(Launch(log: log))
    try await app.ready()
    #expect(log.entries == [1, 5, 1, 5])
    await app.stop()
    var progress: [StepProgress] = []
    for await step in app.progress { progress.append(step) }
    #expect(progress.map(\.name) == ["record", "owner", "skip", "record", "owner"])
    #expect(Set(progress.map(\.id)).count == 5)
}

@Test @MainActor func typedHelperRunsAfterLiveAndRestoredAnswers() async throws {
    struct Link: Ephemeral {
        let log: Log
        @StepBuilder func confirm(_ answer: Int) -> Steps<Int> {
            record(answer, in: log)
            Step("confirm") { answer + 1 }
        }
        var steps: Steps<Int, Int> {
            record(0, in: log)
            Awaiting { .handled($0) } then: { answer in confirm(answer) }
        }
    }
    let app = Hajime.start(Root())
    let log = Log()
    let link = Link(log: log)
    let live = app.spawn(link)
    #expect(live.stepCount == 2)
    live.send(7)
    #expect(try await live.value == 8)
    #expect(log.entries == [0, 2, 7, 5])
    log.entries.removeAll()
    let cold = app.spawn(link, from: .awaiting)
    cold.send(9)
    #expect(try await cold.value == 10)
    #expect(log.entries == [9, 5])
    var skipped: [String] = []
    for await step in cold.progress {
        if case .skipped = step.phase { skipped.append(step.name) }
    }
    #expect(skipped == ["record", "owner"])
    await app.stop()
}

@Test @MainActor func parallelStartsEveryDeclarationInAHelper() async throws {
    struct Boot: Resident {
        let gate: Gate
        let log: Log
        @StepBuilder var inputs: Steps<Void> {
            Step("first") { @MainActor in
                log.entries.append(1)
                await gate.wait()
            }
            Step("second") { @MainActor in log.entries.append(2) }
        }
        var steps: Startup {
            Parallel { inputs }
            Step("after") { @MainActor in log.entries.append(3) }
        }
    }
    let log = Log()
    let app = Hajime.start(Boot(gate: Gate(), log: log))
    try await until { log.entries.count == 2 }
    #expect(log.entries.sorted() == [1, 2])
    #expect(!app.isReady)
    let inputs = app.startupProgress
    #expect(inputs.map(\.name).sorted() == ["first", "second"])
    await app.definition.gate.release()
    try await app.ready()
    #expect(log.entries.last == 3)
    #expect(app.startupProgress.dropLast().map(\.id) == inputs.map(\.id))
    await app.stop()
}

@Test @MainActor func nestedFailureCancelsOuterSiblingBeforeInnerCleanupEnds() async throws {
    struct Boot: Resident {
        let log: Log
        let cleanup: Gate

        @StepBuilder var inputs: Steps<Void> {
            Parallel {
                Step("inner") { @MainActor in
                    log.entries.append(1)
                    await cleanup.wait()
                }
                Step("fail") { @MainActor in
                    try await until { log.entries.count == 2 }
                    throw Problem.offline
                }
            }
        }

        var steps: Startup {
            Parallel {
                Parallel { inputs }
                Step("outer") { @MainActor in
                    log.entries.append(2)
                    defer { if Task.isCancelled { log.entries.append(3) } }
                    try await Task.sleep(for: .seconds(60))
                }
            }
        }
    }
    let log = Log()
    let app = Hajime.start(Boot(log: log, cleanup: Gate()))
    try await until("outer branch cancellation") { log.entries.contains(3) }
    #expect(app.outcome == nil)
    await app.definition.cleanup.release()
    await #expect(throws: Problem.offline) { try await app.ready(timeout: .seconds(2)) }
    await app.stop()
}
