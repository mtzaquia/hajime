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

import Testing
import Hajime

private actor ProgressProbe {
    private var startCount = 0
    private var cancellationCount = 0
    private var mayFinish = false

    func hold() async throws {
        startCount += 1
        do {
            let deadline = TestDeadline("!mayFinish")
            while !mayFinish {
                try deadline.check()
                try await Task.sleep(for: .milliseconds(1))
            }
        } catch is CancellationError {
            cancellationCount += 1
            throw CancellationError()
        }
    }

    func waitForStarts(_ count: Int) async throws {
        let deadline = TestDeadline("startCount < count")
        while startCount < count {
            try deadline.check()
            await Task.yield()
        }
    }

    func waitForCancellations(_ count: Int) async throws {
        let deadline = TestDeadline("cancellationCount < count")
        while cancellationCount < count {
            try deadline.check()
            await Task.yield()
        }
    }

    func finish() {
        mayFinish = true
    }
}

private enum ProgressFailure: Error, Equatable {
    case expected(code: Int)
}

@Suite("Boot progress", .timeLimit(.minutes(1)))
@MainActor
struct BootProgressTests {
    @Test("The declared count includes every occurrence throughout startup")
    func countsDeclaredSteps() async throws {
        let repeated = Plan { Step("same") {} }
        let bootstrap = Hajime.start("app") { _ in
            Parallel {
                repeated
                repeated
            }
            Step("skipped") {}.when { false }
            Background { Step("cache") {} }
        }

        #expect(Hajime.start("empty").stepCount == 0)
        #expect(bootstrap.stepCount == 4)
        await bootstrap.stop()
    }

    @Test("Sequential steps emit running and succeeded phases")
    func emitsEverySequentialPhase() async throws {
        let start = Gate()
        let bootstrap = Hajime.start("app") { _ in
            Step("first") {}.when { await start.wait(); return true }
            Step("second") {}
        }
        var progress = bootstrap.progress.makeAsyncIterator()
        start.open()

        try await bootstrap.ready()

        let firstRunning = try #require(await progress.next())
        let firstSucceeded = try #require(await progress.next())
        let secondRunning = try #require(await progress.next())
        let secondSucceeded = try #require(await progress.next())

        #expect(firstRunning.name == "first")
        #expect(firstRunning.attempt == 1)
        assertRunning(firstRunning.phase)
        #expect(firstSucceeded.id == firstRunning.id)
        assertSucceeded(firstSucceeded.phase)

        #expect(secondRunning.name == "second")
        #expect(secondRunning.id != firstRunning.id)
        assertRunning(secondRunning.phase)
        #expect(secondSucceeded.id == secondRunning.id)
        assertSucceeded(secondSucceeded.phase)
    }

    @Test("A failed step emits its retained failure")
    func emitsFailure() async throws {
        let start = Gate()
        let bootstrap = Hajime.start("app") { _ in
            Step("failing") {
                throw ProgressFailure.expected(code: 17)
            }.when { await start.wait(); return true }
        }
        var progress = bootstrap.progress.makeAsyncIterator()
        start.open()

        await #expect(throws: ProgressFailure.self) {
            try await bootstrap.ready()
        }

        let running = try #require(await progress.next())
        let failed = try #require(await progress.next())
        #expect(failed.id == running.id)
        #expect(!running.isNonFatalFailure)
        #expect(!failed.isNonFatalFailure)
        #expect(failed.phase.isTerminal && !running.phase.isTerminal)
        guard case .failed(let failure) = failed.phase else {
            Issue.record("Expected a failed phase")
            return
        }
        #expect(failure.errorType == "ProgressFailure")
        #expect(
            failure.error as? ProgressFailure == .expected(code: 17)
        )
    }

    @Test("Background work emits continuing before its terminal phase")
    func emitsContinuingWork() async throws {
        let probe = ProgressProbe()
        let start = Gate()
        let bootstrap = Hajime.start("app") { _ in
            Background {
                Step("background") {
                    try await probe.hold()
                }.when { await start.wait(); return true }
            }
        }
        var progress = bootstrap.progress.makeAsyncIterator()
        start.open()

        try await bootstrap.ready()

        let running = try #require(await progress.next())
        let continuing = try #require(await progress.next())
        #expect(continuing.id == running.id)
        assertRunning(running.phase)
        assertContinuing(continuing.phase)
        #expect(!continuing.phase.isTerminal)

        await probe.finish()

        let succeeded = try #require(await progress.next())
        #expect(succeeded.id == running.id)
        assertSucceeded(succeeded.phase)
    }

    @Test("Concurrent progress never regresses a terminal phase")
    func preservesConcurrentPublicationOrder() async throws {
        let stepCount = 500
        let bootstrap = Hajime.start("app") { _ in
            for index in 0..<stepCount {
                Background {
                    Step("background-\(index)") {
                        await Task.yield()
                    }
                }
            }
        }
        let progress = bootstrap.progress
        try await bootstrap.ready()

        var terminalSteps: Set<BootProgress.ID> = []
        for await update in progress {
            switch update.phase {
            case .running, .continuing:
                if terminalSteps.contains(update.id) {
                    Issue.record(
                        "Received an active phase after \(update.name) terminated"
                    )
                }
            case .succeeded, .failed, .cancelled, .skipped:
                terminalSteps.insert(update.id)
                if terminalSteps.count == stepCount { await bootstrap.stop() }
            }
        }

        #expect(terminalSteps.count == stepCount)
    }

    @Test("A background failure emits after readiness remains ready")
    func emitsContainedFailureAfterReadiness() async throws {
        let event = Gate()
        let start = Gate()
        let bootstrap = Hajime.start("app") { _ in
            Background {
                Step("background") {
                    await event.wait()
                    throw ProgressFailure.expected(code: 42)
                }.when { await start.wait(); return true }
            }
        }
        var progress = bootstrap.progress.makeAsyncIterator()
        start.open()

        try await bootstrap.ready()
        let running = try #require(await progress.next())
        let continuing = try #require(await progress.next())
        assertRunning(running.phase)
        assertContinuing(continuing.phase)
        #expect(!continuing.phase.isTerminal)

        event.open()
        let failed = try #require(await progress.next())
        #expect(!running.isNonFatalFailure)
        #expect(!continuing.isNonFatalFailure)
        #expect(failed.isNonFatalFailure)
        var replay = bootstrap.progress.makeAsyncIterator()
        let latest = try #require(await replay.next())
        #expect(latest.isNonFatalFailure)
        #expect(bootstrap.nonFatalFailures.map(\.stepID) == [latest.id])
        guard case .failed(let failure) = failed.phase else {
            Issue.record("Expected a failed phase")
            return
        }
        #expect(
            failure.error as? ProgressFailure == .expected(code: 42)
        )
        #expect(bootstrap.state == .ready)
    }

    @Test("Explicit cancellation emits a cancelled phase")
    func emitsCancellation() async throws {
        let probe = ProgressProbe()
        let bootstrap = Hajime.start("app") { _ in
            Step("suspended") {
                try await probe.hold()
            }
        }
        var progress = bootstrap.progress.makeAsyncIterator()

        try await probe.waitForStarts(1)
        await bootstrap.stop()

        let running = try #require(await progress.next())
        let cancelled = try #require(await progress.next())
        #expect(cancelled.id == running.id)
        assertRunning(running.phase)
        assertCancelled(cancelled.phase)
    }

    @Test("Late subscribers receive the latest reached phases")
    func replaysLatestReachedPhases() async throws {
        let bootstrap = Hajime.start("app") { _ in
            Step("first") {}
            Step("second") {}
        }

        try await bootstrap.ready()
        var progress = bootstrap.progress.makeAsyncIterator()

        let first = try #require(await progress.next())
        let second = try #require(await progress.next())
        #expect([first.name, second.name] == ["first", "second"])
        assertSucceeded(first.phase)
        assertSucceeded(second.phase)
    }

    @Test("Step identity distinguishes duplicate diagnostic names")
    func identifiesStepOccurrences() async throws {
        let bootstrap = Hajime.start("app") { _ in
            Step("configuration") {}
            Step("configuration") {}
        }

        try await bootstrap.ready()
        var progress = bootstrap.progress.makeAsyncIterator()
        let first = try #require(await progress.next())
        let second = try #require(await progress.next())

        #expect(first.name == second.name)
        #expect(first.id != second.id)
    }

    @Test("A replacement closes its predecessor’s progress and owns distinct step identities")
    func replacement() async throws {
        let app = Hajime.start("app")
        let probe = ProgressProbe()
        let plan = Plan { Step("prepare") { try await probe.hold() } }
        let first = app.spawn(.resident("session")) { _ in plan }
        try await probe.waitForStarts(1)
        var progress = first.progress.makeAsyncIterator()
        let running = try #require(await progress.next())
        let second = app.spawn(.resident("session"), policy: .replace) { _ in plan }
        try await probe.waitForCancellations(1)
        try await probe.waitForStarts(2)
        await probe.finish()
        try await second.ready()
        let cancelled = try #require(await progress.next())
        #expect(cancelled.id == running.id)
        assertCancelled(cancelled.phase)
        #expect(await progress.next() == nil)
        var next = second.progress.makeAsyncIterator()
        let final = try #require(await next.next())
        #expect(final.id != running.id)
        #expect(final.attempt == 1)
        assertSucceeded(final.phase)
        await app.stop()
    }

    @Test("Multiple progress subscribers receive the same phases")
    func broadcastsToMultipleSubscribers() async throws {
        let start = Gate()
        let bootstrap = Hajime.start("app") { _ in
            Step("configuration") {}.when { await start.wait(); return true }
        }
        var first = bootstrap.progress.makeAsyncIterator()
        var second = bootstrap.progress.makeAsyncIterator()
        start.open()

        try await bootstrap.ready()

        for phase in [
            try #require(await first.next()).phase,
            try #require(await second.next()).phase,
        ] {
            assertRunning(phase)
        }
        for phase in [
            try #require(await first.next()).phase,
            try #require(await second.next()).phase,
        ] {
            assertSucceeded(phase)
        }
    }

    @Test("An app task started by a released group does not extend the progress stream")
    func independentTaskLifetime() async throws {
        let owner = Hajime.start("owner")
        let hold = owner.spawn(.ephemeral("hold"))
        let spawned = owner.spawn(.ephemeral("spawned", Task<Void, any Error>.self))
        var boot: Hajime.Cycle? = Hajime.start("app") { _ in
            Background {
                Step("launch") {
                    let child = Task { try await hold.value }
                    spawned.finish(with: .success(child))
                }
            }
        }
        let stream = try #require(boot?.progress)
        let child = try await spawned.value
        try await boot?.ready()
        boot = nil
        for await _ in stream {}
        #expect(hold.isPending)
        hold.finish()
        try await child.value
        await owner.stop()
    }

    @Test("A progress stream finishes when the root is released")
    func finishesOnRootRelease() async throws {
        let probe = ProgressProbe()
        var bootstrap: Hajime.Cycle? = Hajime.start("app") { _ in
            Step("suspended") {
                try await probe.hold()
            }
        }
        weak let weakRoot = bootstrap
        var progress = bootstrap!.progress.makeAsyncIterator()

        try await probe.waitForStarts(1)
        let running = try #require(await progress.next())
        assertRunning(running.phase)

        bootstrap = nil

        let cancelled = try #require(await progress.next())
        assertCancelled(cancelled.phase)
        #expect(await progress.next() == nil)
        #expect(weakRoot == nil)
    }

    private func assertRunning(_ phase: BootProgress.Phase) {
        guard case .running = phase else {
            Issue.record("Expected a running phase")
            return
        }
    }

    private func assertContinuing(_ phase: BootProgress.Phase) {
        guard case .continuing = phase else {
            Issue.record("Expected a continuing phase")
            return
        }
    }

    private func assertSucceeded(_ phase: BootProgress.Phase) {
        guard case .succeeded = phase else {
            Issue.record("Expected a succeeded phase")
            return
        }
    }

    private func assertCancelled(_ phase: BootProgress.Phase) {
        guard case .cancelled = phase else {
            Issue.record("Expected a cancelled phase")
            return
        }
    }

}
