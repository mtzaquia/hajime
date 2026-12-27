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
        let boot = Bootstrap("launch", instrumentation: timing) { plan }
        boot.start()
        try await boot.waitUntilReady()
        await boot.cancel()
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
        let boot = Bootstrap { prepare() }
        #expect(boot.stepCount == 3)
        boot.start()
        try await boot.waitUntilReady()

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
        let boot = Bootstrap {
            Background { Step("refresh") { throw Offline() } }
        }
        let live = boot.progress
        boot.start()
        try await boot.waitUntilReady()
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
        await boot.cancel()
    }

    @Test("A normal link waits for initialization and a separate unlock")
    func navigation() async throws {
        let boot = Bootstrap { prepare() }
        let unlocked = Resumable<Void>("unlocked")
        let plan = Plan {
            boot.readiness
            unlocked
            Step("navigate") { #expect(boot.isReady) }
        }
        let link = Task { try await plan.run() }
        boot.start()
        unlocked.resume()
        try await link.value
        try await plan.run()
    }

    @Test("New and restored callbacks use the same completion plan", arguments: [false, true])
    func linking(restoring: Bool) async throws {
        let boot = Bootstrap { prepare() }
        let opened = Resumable<Void>("opened")
        let confirmed = Resumable<Int>("confirmed")
        @Sendable func finish(_ input: Int) -> Plan {
            Plan {
                boot.readiness
                Step("complete") { confirmed.resume(returning: input) }
            }
        }

        let linking: Resumable<Int>
        if restoring {
            linking = Resumable<Int>("link") { input in finish(input) }
        } else {
            linking = Resumable<Int>("link") {
                Step("open") { opened.resume() }
            } resume: { input in
                finish(input)
            }
        }

        linking.resume(returning: 42)
        boot.start()
        #expect(try await linking.value == 42)
        #expect(try await confirmed.value == 42)
        #expect(opened.state == (restoring ? .awaitingResume : .completed))
    }

    @Test("An independent callback keeps the name of a direct dependency error")
    func cycleDiagnostics() async throws {
        let owner = Resumable<Resumable<Void>>("owner")
        let operation = Resumable<Void>("operation") {
            Step("cycle") { try await owner.value.value }
        }
        owner.resume(returning: operation)
        await #expect {
            try await operation.value
        } throws: { error in
            error is Hajime.DependencyCycle
        }
        guard case .failed(let failure) = operation.state else {
            Issue.record("Expected a dependency error")
            return
        }
        #expect(failure.errorType == "DependencyCycle")
    }

    @Test("A lazy registration shares input across readers")
    func registration() async throws {
        let started = Resumable<Void>("started")
        let registration = Resumable<Int>("token") {
            Step("register") { started.resume() }
        }
        let first = Task { try await registration.value }
        try await started.value
        registration.resume(returning: 123)
        #expect(try await first.value == 123)
        #expect(try await registration.value == 123)
    }
}
