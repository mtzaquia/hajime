//
//  Copyright (c) 2026 @mtzaquia
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

import Hajime
import Testing

@Suite("Public Hajime examples")
@MainActor
struct ConsumerTests {
    @Test("Intervals and measurements name the same owner across plans and bootstraps")
    func instrumentationNames() async throws {
        let (names, sink) = AsyncStream.makeStream(of: String.self)
        let timing = Instrumentation.intervals { interval in
            guard interval.scope == .plan || interval.scope == .bootstrap else { return nil }
            return { measurement in
                #expect(measurement.name == interval.name)
                #expect(measurement.runID == interval.runID)
                sink.yield(measurement.name)
            }
        }
        let plan = Plan("refresh") { Step("load") {} }
        try await plan.run(instrumentation: timing)
        let boot = Hajime.start("launch", instrumentation: timing) { _ in plan }
        try await boot.ready()
        await boot.stop()
        sink.finish()
        var received: [String] = []
        for await name in names { received.append(name) }
        #expect(received == ["refresh", "launch"])
    }

    private func prepare() -> Plan {
        Plan {
            Parallel {
                Step("configuration") {}
                Step("session") {}.when { false }
            }
            Step("routing") {}
        }
    }

    @Test("An extracted sequence exposes declarations and replays final progress")
    func progress() async throws {
        let boot = Hajime.start("app") { _ in prepare() }
        #expect(boot.stepCount == 3)
        try await boot.ready()

        var completed = Set<BootProgress.ID>()
        var points = 0
        let weights = ["configuration": 5, "session": 10, "routing": 85]
        for await step in boot.progress where step.phase.isTerminal {
            #expect(step.attempt == 1)
            switch step.phase {
            case .succeeded, .skipped:
                if completed.insert(step.id).inserted {
                    points += weights[step.name, default: 0]
                }
            default:
                Issue.record("Unexpected outcome")
                return
            }
            if completed.count == boot.stepCount { break }
        }
        #expect(points == 100)
    }

    @Test("A late observer can identify a contained failure with no phase history")
    func containedFailure() async throws {
        struct Offline: Error {}
        let boot = Hajime.start("app") { _ in
            Background { Step("refresh") { throw Offline() } }
        }
        let live = boot.progress
        try await boot.ready()
        for await step in live where step.phase.isTerminal {
            #expect(step.isNonFatalFailure)
            break
        }
        var replay = boot.progress.makeAsyncIterator()
        let step = try #require(await replay.next())
        #expect(step.isNonFatalFailure)
        if case .failed(let failure) = step.phase {
            #expect(failure.error is Offline)
        } else {
            Issue.record("Missing failure")
        }
        await boot.stop()
    }

    @Test("A single plan looks up each new lock")
    func navigation() async throws {
        let app = Hajime.start("app") { _ in prepare() }
        var gate: Hajime.Ephemeral<Void>?
        var visits = 0
        let plan = Plan {
            app.ready
            Step("unlock") { @MainActor in try await gate?.value }
            Step("navigate") { @MainActor in visits += 1 }
        }
        for _ in 0..<2 {
            gate = app.spawn(.ephemeral("unlock"), events: { .on(Bool.self) { _ in .finish {} } })
            let link = Task { try await plan.run() }
            app.send(true)
            try await link.value
        }
        #expect(visits == 2)
        await app.stop()
    }

    @Test("New and restored callbacks share completion", arguments: [false, true])
    func linking(restoring: Bool) async throws {
        let app = Hajime.start("app") { _ in prepare() }
        var opened = false
        let linking = app.spawn(.ephemeral("link")) { _ in
            if !restoring { Step("open") { @MainActor in opened = true } }
        } events: {
            .on(Int.self) { input in
                .finish {
                    try await app.ready()
                    return input
                }
            }
        }
        app.send(42)
        #expect(try await linking.value == 42)
        #expect(opened != restoring)
        await app.stop()
    }

    @Test("Direct and structured self-waits report DependencyCycle", arguments: [false, true])
    func cycleDiagnostics(structured: Bool) async throws {
        let app = Hajime.start("app")
        var operation: Hajime.Ephemeral<Int>!
        operation = app.spawn(.ephemeral("operation", Int.self), events: {
            .on(Int.self) { _ in
                .finish { @MainActor in
                    let current = try #require(operation)
                    if structured {
                        async let value = current.value
                        return try await value
                    }
                    return try await current.value
                }
            }
        })
        app.send(1)
        await #expect(throws: Hajime.DependencyCycle.self) { _ = try await operation.value }
        guard case .failed(let failure) = operation.state else {
            Issue.record("Expected a dependency error")
            return
        }
        #expect(failure.errorType == "DependencyCycle")
        await app.stop()
    }

    @Test("A registration shares a typed input across readers")
    func registration() async throws {
        let app = Hajime.start("app")
        let registration = app.spawn(.ephemeral("token"), events: { .on(Int.self) { token in .finish { token } } })
        let first = Task { try await registration.value }
        app.send(123)
        #expect(try await first.value == 123)
        #expect(try await registration.value == 123)
        await app.stop()
    }
}
