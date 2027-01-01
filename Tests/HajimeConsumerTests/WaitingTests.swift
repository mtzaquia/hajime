import Hajime
import Observation
import Testing

private struct Prompt: Request {
    let id: Int
    init(_ id: Int = 0) { self.id = id }
}

@MainActor private final class Prompts {
    var pending: [Int: PendingRequest<Prompt>] = [:]
    var cleaningUp = false
}

private struct Provider: Resident {
    let prompts: Prompts
    var requests: Requests {
        .handle(Prompt.self) { @MainActor request in
            prompts.pending[request.input.id] = request
        }
    }
}

private extension StepProgress {
    var phaseName: String {
        switch phase {
        case .skipped: "skipped"
        case .running: "running"
        case .waiting: "waiting"
        case .continuing: "continuing"
        case .succeeded: "succeeded"
        case .failed: "failed"
        case .cancelled: "cancelled"
        }
    }
}

private func phases(_ progress: AsyncStream<StepProgress>) async -> [String] {
    var values: [String] = []
    for await step in progress { values.append(step.phaseName) }
    return values
}

@MainActor struct WaitingTests {
    @Test(arguments: [true, false])
    func acceptedAnswerIsVisibleBeforeTheRequestResumes(readSnapshotFirst: Bool) async throws {
        struct Run: Resident {
            var steps: Startup {
                Step("unlock") { run in try await run.request(Prompt()) }
            }
        }

        let prompts = Prompts()
        let root = Hajime.start(Provider(prompts: prompts))
        let run = root.spawn(Run())
        let live = run.progress
        try await until { run.startupProgress.first?.phaseName == "waiting" }
        let request = try #require(prompts.pending[0])
        let parked = try #require(run.startupProgress.first)
        let beforeAnswer = run.progress
        let changes = Log()
        withObservationTracking {
            _ = run.startupProgress
        } onChange: {
            MainActor.assumeIsolated {
                changes.entries.append(run.startupProgress.first?.phaseName == "running" ? 1 : 0)
            }
        }

        // No suspension between accepting the answer and either kind of read.
        #expect(request.finish())
        let firstStream = readSnapshotFirst ? nil : run.progress
        let current = try #require(run.startupProgress.first)
        let afterAnswer = firstStream ?? run.progress
        #expect(current.id == parked.id)
        #expect(current.phaseName == "running")
        #expect(parked.phaseName == "waiting")
        #expect(!request.finish())
        #expect(!run.isReady)
        let secondReplay = run.progress

        try await run.ready(timeout: .seconds(2))
        #expect(changes.entries == [1])
        await root.stop()
        #expect(await phases(live) == ["running", "waiting", "running", "succeeded"])
        #expect(await phases(beforeAnswer) == ["waiting", "running", "succeeded"])
        #expect(await phases(afterAnswer) == ["running", "succeeded"])
        #expect(await phases(secondReplay) == ["running", "succeeded"])
    }

    @Test func observesTheWaitBetweenSetupAndCleanup() async throws {
        struct Run: Resident {
            let prompts: Prompts
            let setup = Gate()
            let cleanup = Gate()
            var steps: Startup {
                Step("unlock") { run in try await run.request(Prompt()) }
            }
            var requests: Requests {
                .handle(Prompt.self) { @MainActor request in
                    prompts.pending[0] = request
                    request.onStop { @MainActor _ in
                        prompts.cleaningUp = true
                        await cleanup.wait()
                    }
                    await setup.wait()
                }
            }
        }

        let prompts = Prompts()
        let run = Hajime.start(Run(prompts: prompts))
        let live = run.progress
        try await until { prompts.pending[0] != nil }
        let step = try #require(run.startupProgress.first)
        #expect(step.phaseName == "running")
        let changes = Log()
        func observe() {
            withObservationTracking {
                _ = run.startupProgress
            } onChange: {
                MainActor.assumeIsolated {
                    changes.entries.append(run.startupProgress.first?.phaseName == "waiting" ? 1 : 0)
                }
            }
        }
        observe()
        await run.definition.setup.release()
        try await until { run.startupProgress.first?.phaseName == "waiting" }
        #expect(changes.entries == [1])
        #expect(!run.isReady && run.stepCount == 1)
        var replay = run.progress.makeAsyncIterator()
        let waiting = try #require(await replay.next())
        #expect(waiting.id == step.id && waiting.phaseName == "waiting")
        #expect(!waiting.phase.isTerminal)

        observe()
        let request = try #require(prompts.pending[0])
        #expect(await Task.detached { request.finish() }.value)
        try await until { prompts.cleaningUp }
        #expect(changes.entries == [1, 0])
        #expect(run.startupProgress.first?.phaseName == "running")
        #expect(!run.isReady)
        await run.definition.cleanup.release()
        try await run.ready(timeout: .seconds(2))
        #expect(run.startupProgress.map(\.id) == [step.id])
        await run.stop()
        #expect(await phases(live) == ["running", "waiting", "running", "succeeded"])
    }

    @Test func requestsResolvedDuringSetupNeverWait() async throws {
        struct Missing: Request {}
        struct Run: Resident {
            var steps: Startup {
                Step("ask") { run in
                    try await run.request(Prompt(0))
                    await #expect(throws: RequestError.abandoned) { try await run.request(Prompt(1)) }
                    await #expect(throws: Problem.offline) { try await run.request(Prompt(2)) }
                    await #expect(throws: RequestError.unhandled) { try await run.request(Missing()) }
                }
            }
            var requests: Requests {
                .handle(Prompt.self) { request in
                    if request.input.id == 1 { return }
                    request.finish()
                    await Task.yield()
                    if request.input.id == 2 { throw Problem.offline }
                }
            }
        }
        let run = Hajime.start(Run())
        let live = run.progress
        try await run.ready(timeout: .seconds(2))
        await run.stop()
        #expect(await phases(live) == ["running", "succeeded"])
    }

    @Test func withdrawalDuringSetupNeverWaits() async throws {
        struct Run: Resident {
            let prompts: Prompts
            var steps: Startup {
                Step("ask") { run in try await run.request(Prompt()) }
            }
            var requests: Requests {
                .handle(Prompt.self) { @MainActor request in
                    prompts.pending[0] = request
                    try? await Task.sleep(for: .seconds(30))
                }
            }
        }
        let prompts = Prompts()
        let run = Hajime.start(Run(prompts: prompts))
        let live = run.progress
        try await until { prompts.pending[0] != nil }
        await run.stop()
        #expect(prompts.pending[0]?.finish() == false)
        #expect(await phases(live) == ["running", "cancelled"])
    }

    @Test func timeoutAfterSetupEndsAnExistingWait() async throws {
        struct Run: Resident {
            var steps: Startup {
                Step("ask") { run in try await run.request(Prompt(), timeout: .milliseconds(250)) }
            }
        }
        let prompts = Prompts()
        let root = Hajime.start(Provider(prompts: prompts))
        let run = root.spawn(Run())
        let live = run.progress
        await #expect(throws: Timeout.self) { try await run.ready() }
        #expect(prompts.pending[0]?.finish() == false)
        #expect(await phases(live) == ["running", "waiting", "running", "failed"])
        await root.stop()
    }

    @Test func oneWaitAcrossOverlappingRequests() async throws {
        struct Run: Resident {
            let proceed = Gate()
            let log: Log
            var steps: Startup {
                Step("ask") { @MainActor run in
                    async let first: Void = run.request(Prompt(1))
                    await proceed.wait()
                    try await run.request(Prompt(2))
                    log.entries.append(2)
                    try await first
                }
            }
        }
        let prompts = Prompts()
        let root = Hajime.start(Provider(prompts: prompts))
        let run = root.spawn(Run(log: Log()))
        let live = run.progress
        try await until { run.startupProgress.first?.phaseName == "waiting" }
        await run.definition.proceed.release()
        try await until { prompts.pending[2] != nil }
        prompts.pending[2]?.finish()
        try await until { run.definition.log.entries == [2] }
        #expect(run.startupProgress.first?.phaseName == "waiting")
        prompts.pending[1]?.finish()
        try await run.ready(timeout: .seconds(2))
        await root.stop()
        #expect(await phases(live) == ["running", "waiting", "running", "succeeded"])
    }

    @Test func parallelWaitsStayWithTheirOccurrenceAndExecution() async throws {
        struct Run: Resident {
            var steps: Startup {
                Parallel {
                    Step("prompt") { run in try await run.request(Prompt(1)) }
                    Step("prompt") { run in try await run.request(Prompt(2)) }
                }
            }
        }
        let prompts = Prompts()
        let root = Hajime.start(Provider(prompts: prompts))
        let run = root.spawn(Run())
        try await until { run.startupProgress.map(\.phaseName) == ["waiting", "waiting"] }
        let ids = run.startupProgress.map(\.id)
        #expect(Set(ids).count == 2)
        #expect(root.startupProgress.isEmpty)
        prompts.pending[2]?.finish()
        try await until { run.startupProgress.contains { $0.phaseName == "succeeded" } }
        #expect(run.startupProgress.map(\.phaseName).sorted() == ["succeeded", "waiting"])
        let first = try #require(prompts.pending[1])
        let next = root.spawn(Run())
        try await until { next.startupProgress.map(\.phaseName) == ["waiting", "waiting"] }
        #expect(!first.finish())
        #expect(run.startupProgress.map(\.id) == ids)
        #expect(run.startupProgress.map(\.phaseName).sorted() == ["cancelled", "succeeded"])
        #expect(Set(ids).isDisjoint(with: next.startupProgress.map(\.id)))
        await root.stop()
    }

    @Test func anEscapedRequestCannotReopenACompletedStep() async throws {
        @MainActor final class Reader {
            var task: Task<Void, any Error>?
        }
        struct Run: Resident {
            let provider: Execution<Provider>
            let reader: Reader
            var steps: Startup {
                Step("ask") { @MainActor run in
                    reader.task = Task { try await provider.request(Prompt()) }
                    try await until { run.startupProgress.first?.phaseName == "waiting" }
                }
            }
        }
        let prompts = Prompts()
        let root = Hajime.start(Provider(prompts: prompts))
        let reader = Reader()
        let run = root.spawn(Run(provider: root, reader: reader))
        let live = run.progress
        try await run.ready(timeout: .seconds(2))
        #expect(prompts.pending[0]?.finish() == true)
        try await reader.task?.value
        #expect(run.startupProgress.first?.phaseName == "succeeded")
        await root.stop()
        #expect(await phases(live) == ["running", "waiting", "succeeded"])
    }

    @Test(arguments: [true, false])
    func callbackRequestsDoNotBelongToThePublishingStep(fromObserver: Bool) async throws {
        struct Listener: Resident {
            let ask: @MainActor @Sendable () -> Void
            var events: Events {
                .on(Int.self) { _ in
                    ask()
                    return .handled
                }
            }
        }
        struct Run: Resident {
            let listener: Execution<Listener>
            let done: Gate
            let fromObserver: Bool
            var steps: Startup {
                Step("publish") { @MainActor run in
                    if fromObserver { run.spawn(Session()) } else { listener.send(1) }
                    await done.wait()
                }
            }
        }
        let provider = Hajime.start(Provider(prompts: Prompts()))
        let done = Gate()
        let listener = Hajime.start(Listener {
            Task {
                await #expect(throws: Timeout.self) {
                    try await provider.request(Prompt(), timeout: .milliseconds(250))
                }
                await done.release()
            }
        })
        try await listener.ready()
        let run = Hajime.start(Run(listener: listener, done: done, fromObserver: fromObserver))
        let live = run.progress
        withObservationTracking {
            _ = run[current: Session.self]
        } onChange: {
            MainActor.assumeIsolated { listener.definition.ask() }
        }
        try await run.ready(timeout: .seconds(2))
        #expect(provider.definition.prompts.pending[0] != nil)
        await run.stop()
        #expect(await phases(live) == ["running", "succeeded"])
        await listener.stop()
        await provider.stop()
    }

    @Test(arguments: [Duration.zero, .milliseconds(250)])
    func continuingTakesPrecedence(_ budget: Duration) async throws {
        struct Run: Resident {
            let budget: Duration
            var steps: Startup {
                Background(waitingUpTo: budget) {
                    Step("ask") { run in try await run.request(Prompt()) }
                }
            }
        }
        let prompts = Prompts()
        let root = Hajime.start(Provider(prompts: prompts))
        let run = root.spawn(Run(budget: budget))
        let live = run.progress
        try await run.ready(timeout: .seconds(2))
        try await until { prompts.pending[0] != nil }
        #expect(run.startupProgress.first?.phaseName == "continuing")
        prompts.pending[0]?.finish(with: .failure(Problem.offline))
        try await until { run.startupProgress.first?.isNonFatalFailure == true }
        #expect(run.isReady)
        await root.stop()
        let start = budget == .zero ? ["running"] : ["running", "waiting"]
        #expect(await phases(live) == start + ["continuing", "failed"])
        var replay = run.progress.makeAsyncIterator()
        #expect(await replay.next()?.isNonFatalFailure == true)
    }

    @Test func ephemeralRequestIsSeparateFromAwaiting() async throws {
        struct Flow: Ephemeral {
            var steps: Steps<Void, Int> {
                Step("prompt") { flow in try await flow.request(Prompt(), timeout: .seconds(2)) }
                Awaiting { _ in .handled(()) } then: { _ in Step("done") {} }
            }
        }
        let prompts = Prompts()
        let root = Hajime.start(Provider(prompts: prompts))
        let flow = root.spawn(Flow())
        var updates = flow.progress.makeAsyncIterator()
        #expect(await updates.next()?.phaseName == "running")
        #expect(await updates.next()?.phaseName == "waiting")
        guard case .running = flow.state else {
            Issue.record("Only the event matcher enters awaiting")
            await root.stop()
            return
        }
        prompts.pending[0]?.finish()
        try await until { if case .awaiting = flow.state { true } else { false } }
        #expect(flow.stepCount == 1)
        root.send(1)
        try await flow.value
        var rest: [String] = []
        while let step = await updates.next() { rest.append(step.phaseName) }
        #expect(rest == ["running", "succeeded", "running", "succeeded"])
        await root.stop()
    }
}
