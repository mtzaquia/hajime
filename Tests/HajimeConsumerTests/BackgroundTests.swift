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

import Foundation
import Testing
import Hajime

private actor StepTrace {
    private(set) var events: [String] = []
    private(set) var executionCount = 0
    private(set) var cancellationCount = 0
    private var isReleased = false

    func append(_ event: String) {
        events.append(event)
    }

    func hold(_ name: String) async throws {
        executionCount += 1
        events.append("\(name)-started")

        do {
            let deadline = TestDeadline("!isReleased")
            while !isReleased {
                try deadline.check()
                try await Task.sleep(for: .milliseconds(1))
            }
            events.append("\(name)-finished")
        } catch is CancellationError {
            cancellationCount += 1
            events.append("\(name)-cancelled")
            throw CancellationError()
        }
    }

    func waitForEvent(_ event: String) async throws {
        let deadline = TestDeadline("!events.contains(event)")
        while !events.contains(event) {
            try deadline.check()
            await Task.yield()
        }
    }

    func waitForCancellation() async throws {
        let deadline = TestDeadline("cancellationCount == 0")
        while cancellationCount == 0 {
            try deadline.check()
            await Task.yield()
        }
    }

    func release() {
        isReleased = true
    }
}

private actor StepPriorityProbe {
    private var priority: TaskPriority?
    private var hasStarted = false
    private var isReleased = false

    func holdAndRecordPriority() async throws {
        hasStarted = true
        let deadline = TestDeadline("!isReleased")
        while !isReleased {
            try deadline.check()
            await Task.yield()
        }

        let priority = Task.currentPriority
        self.priority = priority
    }

    func waitUntilStarted() async throws {
        let deadline = TestDeadline("!hasStarted")
        while !hasStarted {
            try deadline.check()
            await Task.yield()
        }
    }

    func release() {
        isReleased = true
    }

    func waitForPriority() async throws -> TaskPriority {
        let deadline = TestDeadline("priority == nil")
        while priority == nil {
            try deadline.check()
            await Task.yield()
        }
        return try #require(priority)
    }
}

private actor ReplacementStepProbe {
    private var executionCount = 0
    private var expectedStartCount = 0
    private var activeCount = 0
    private var releaseFirstExecution = false
    private(set) var maximumActiveCount = 0
    private(set) var observedCancellation = false

    func execute() async throws {
        executionCount += 1
        let execution = executionCount
        activeCount += 1
        maximumActiveCount = max(maximumActiveCount, activeCount)
        defer { activeCount -= 1 }

        guard execution == 1 else { return }
        let deadline = TestDeadline("!releaseFirstExecution")
        while !releaseFirstExecution {
            try deadline.check()
            if Task.isCancelled {
                observedCancellation = true
            }
            await Task.yield()
        }
    }

    func waitForCurrentExecution() async throws {
        expectedStartCount += 1
        let count = expectedStartCount
        let deadline = TestDeadline("executionCount < count")
        while executionCount < count {
            try deadline.check()
            await Task.yield()
        }
    }

    func releaseFirst() {
        releaseFirstExecution = true
    }

    func waitUntilInactive() async throws {
        let deadline = TestDeadline("activeCount > 0")
        while activeCount > 0 {
            try deadline.check()
            await Task.yield()
        }
    }
}

private enum BackgroundFailure: Error {
    case expected
}

@Suite("Background groups", .timeLimit(.minutes(1)))
@MainActor
struct BackgroundTests {
    @Test("A failing parallel sibling cancels a budgeted driver before cleanup finishes")
    func cancelBudgetedBranch() async throws {
        let active = Gate()
        let started = Gate()
        let cleanup = ReplacementStepProbe()
        let cancelledBudget = Gate()
        let boot = Hajime.start("app", instrumentation: .measurements { measurement in
            if case .readinessBudget = measurement.scope, measurement.outcome == .cancelled {
                cancelledBudget.open()
            }
        }) { _ in
            Parallel {
                Background(waitingUpTo: .seconds(30)) {
                    Step("active") { started.open(); await active.wait() }
                    Step("commit") { Issue.record("Cancelled driver continued") }
                }
                Step("cleanup") { try await cleanup.execute() }
                Step("fail") {
                    try await cleanup.waitForCurrentExecution()
                    await started.wait()
                    throw BackgroundFailure.expected
                }
            }
        }
        await cancelledBudget.wait()
        // Resume before the third branch can finish unwinding.
        active.open()
        await cleanup.releaseFirst()
        await #expect(throws: BackgroundFailure.self) { try await boot.ready() }
        await boot.stop()
    }

    @Test("An immediate background step releases readiness and keeps running")
    func immediatelyReleasesReadiness() async throws {
        let trace = StepTrace()
        let bootstrap = Hajime.start("app") { _ in
            Background {
                Step("warm-cache") {
                    try await trace.hold("warm-cache")
                }
            }

            Step("prepare-routing") {
                try await trace.waitForEvent("warm-cache-started")
                await trace.append("ready-chain-finished")
            }
        }

        try await bootstrap.ready()

        #expect(bootstrap.isReady)
        #expect(await trace.events == [
            "warm-cache-started",
            "ready-chain-finished",
        ])

        await trace.release()
        await waitForCompletion(of: "warm-cache", in: bootstrap)
        #expect(await trace.executionCount == 1)
        #expect(await trace.events.last == "warm-cache-finished")
    }

    @Test("A late failure is contained after immediate readiness release")
    func containsImmediateFailure() async throws {
        let event = Gate()
        let bootstrap = Hajime.start("app") { _ in
            Background {
                Step("eventually-fails") {
                    await event.wait()
                    throw BackgroundFailure.expected
                }
            }
        }

        try await bootstrap.ready()
        #expect(bootstrap.state == .ready)

        event.open()
        await waitForCompletion(of: "eventually-fails", in: bootstrap)
        #expect(bootstrap.state == .ready)
    }

    @Test("Post-readiness observation preserves the step priority")
    func preservesStepPriority() async throws {
        let probe = StepPriorityProbe()
        let bootstrap = Hajime.start("app") { _ in
            Background {
                Step("warm-cache", priority: .utility) {
                    try await probe.holdAndRecordPriority()
                }
            }
        }

        try await probe.waitUntilStarted()
        try await bootstrap.ready()
        for _ in 0..<10 {
            await Task.yield()
        }
        await probe.release()
        let priority = try await probe.waitForPriority()
        await waitForCompletion(of: "warm-cache", in: bootstrap)

        #expect(priority == .utility)
    }

    @Test("Completion before the budget behaves like a blocking step")
    func completesBeforeBudget() async throws {
        let trace = StepTrace()
        let bootstrap = Hajime.start("app") { _ in
            Background(waitingUpTo: .seconds(1)) {
                Step("configuration") {
                    await trace.append("configuration")
                }
            }

            Step("routing") {
                await trace.append("routing")
            }
        }

        try await bootstrap.ready()

        #expect(await trace.events == ["configuration", "routing"])
    }

    @Test("Failure before the budget still fails boot")
    func propagatesFailureBeforeBudget() async throws {
        let bootstrap = Hajime.start("app") { _ in
            Background(waitingUpTo: .seconds(1)) {
                Step("configuration") {
                    throw BackgroundFailure.expected
                }
            }
        }

        await #expect(throws: BackgroundFailure.self) {
            try await bootstrap.ready()
        }
        var replay = bootstrap.progress.makeAsyncIterator()
        let failed = try #require(await replay.next())
        #expect(!failed.isNonFatalFailure)
        #expect(bootstrap.nonFatalFailures.isEmpty)
        guard case .failed = bootstrap.state else {
            Issue.record("Expected boot to fail")
            return
        }
    }

    @Test("Budget expiry releases readiness without restarting the step")
    func demotesOneRunningStep() async throws {
        let trace = StepTrace()
        let bootstrap = Hajime.start("app") { _ in
            Background(waitingUpTo: .milliseconds(5)) {
                Step("restore-content") {
                    try await trace.hold("restore-content")
                }
            }

            Step("routing") {
                await trace.append("routing")
            }
        }

        try await bootstrap.ready()

        #expect(bootstrap.isReady)
        // Dispatch can take longer than the budget. The sequence must
        // advance without waiting for the operation to finish in either order.
        try await trace.waitForEvent("restore-content-started")
        #expect(await trace.executionCount == 1)
        #expect(await trace.events.contains("routing"))

        await trace.release()
        await waitForCompletion(of: "restore-content", in: bootstrap)
        #expect(await trace.executionCount == 1)
        #expect(await trace.events.last == "restore-content-finished")
    }

    @Test("Failure after budget expiry does not revoke readiness")
    func containsFailureAfterBudget() async throws {
        let event = Gate()
        let bootstrap = Hajime.start("app") { _ in
            Background(waitingUpTo: .milliseconds(5)) {
                Step("eventually-fails") {
                    await event.wait()
                    throw BackgroundFailure.expected
                }
            }
        }

        try await bootstrap.ready()
        #expect(bootstrap.state == .ready)

        event.open()
        await waitForCompletion(of: "eventually-fails", in: bootstrap)
        #expect(bootstrap.state == .ready)
        var replay = bootstrap.progress.makeAsyncIterator()
        let failed = try #require(await replay.next())
        #expect(failed.isNonFatalFailure)
        #expect(bootstrap.nonFatalFailures.map(\.stepID) == [failed.id])
    }

    @Test("A failure before release stays fatal while a sibling tears down")
    func failureBeforeRelease() async throws {
        let probe = ReplacementStepProbe()
        let boot = Hajime.start("app") { _ in
            Background(waitingUpTo: .milliseconds(200)) {
                Parallel {
                    Step("sibling") { try await probe.execute() }
                    Step("failure") {
                        try await probe.waitForCurrentExecution()
                        throw BackgroundFailure.expected
                    }
                }
            }
            Step("unexpected") { Issue.record("A failed group released readiness") }
        }
        let deadline = TestDeadline("sibling was not cancelled")
        while !(await probe.observedCancellation) {
            try deadline.check()
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(250))
        #expect(boot.state == .initializing)
        await probe.releaseFirst()
        await #expect(throws: BackgroundFailure.self) { try await boot.ready() }
        #expect(boot.nonFatalFailures.isEmpty)
    }

    @Test("A shared budget releases the sequence while the same group keeps running")
    func sharedBudget() async throws {
        let first = Gate()
        let second = Gate()
        let trace = StepTrace()
        let bootstrap = Hajime.start("app") { _ in
            Background(waitingUpTo: .milliseconds(5)) {
                Step("one") { await first.wait() }
                Step("two") {
                    await trace.append("two")
                    await second.wait()
                    throw BackgroundFailure.expected
                }
                Step("three") { await trace.append("three") }
            }
            Step("required") { await trace.append("required") }
        }
        try await bootstrap.ready()
        #expect(await trace.events == ["required"])
        first.open()
        try await trace.waitForEvent("two")
        second.open()
        await waitForCompletion(of: "two", in: bootstrap)
        #expect(await trace.events == ["required", "two"])
        #expect(bootstrap.nonFatalFailures.map(\.name) == ["two"])
        #expect(bootstrap.isReady)
    }

    @Test("Parallel branches can release independently", arguments: [Duration.zero, .milliseconds(-1)])
    func independentBudgets(immediate: Duration) async throws {
        let owner = Hajime.start("app")
        let fast = owner.spawn(.ephemeral("fast"))
        let slow = owner.spawn(.ephemeral("slow"))
        let boot = owner.spawn(.resident("session")) { _ in
            Parallel {
                Background(waitingUpTo: immediate) { slow.wait }
                Background(waitingUpTo: .seconds(10)) { fast.wait }
            }
        }
        var started = Set<String>()
        for await item in boot.progress {
            started.insert(item.name)
            if started.count == 2 { break }
        }
        #expect(!boot.isReady)
        fast.finish()
        try await boot.ready()
        #expect(slow.isPending)
        await boot.stop()
        #expect(slow.isPending)
        slow.finish()
        try await slow.value
        await owner.stop()
    }

    @Test("Cancelling after readiness cancels an outstanding callback wait")
    func cancelsOutstandingWait() async throws {
        let owner = Hajime.start("app")
        let token = owner.spawn(.ephemeral("push-registration"))
        let session = owner.spawn(.resident("session")) { _ in
            Background(waitingUpTo: .milliseconds(5)) { token.wait }
        }
        try await session.ready()
        for await item in session.progress {
            if case .continuing = item.phase { break }
        }
        await session.stop()
        var replay = session.progress.makeAsyncIterator()
        let last = try #require(await replay.next())
        guard case .cancelled = last.phase else { Issue.record("Expected cancellation"); return }
        #expect(token.isPending)
        await owner.stop()
    }

    @Test("Releasing the root cancels its outstanding step")
    func cancellationFollowsRootOwnership() async throws {
        let trace = StepTrace()
        var bootstrap: Hajime.Cycle? = Hajime.start("app") { _ in
            Background {
                Step("warm-cache") {
                    try await trace.hold("warm-cache")
                }
            }
        }

        try await bootstrap?.ready()
        try await trace.waitForEvent("warm-cache-started")
        bootstrap = nil
        try await trace.waitForCancellation()

        #expect(await trace.events.contains("warm-cache-cancelled"))
    }

    @Test("Replacement waits for released steps to return")
    func joinsReleasedStepsBeforeReplacement() async throws {
        let probe = ReplacementStepProbe()
        let app = Hajime.start("app")
        func replace() -> Hajime.Cycle {
            app.spawn(.resident("session"), policy: .replace) { _ in
                Background { Step("warm-cache") { try await probe.execute() } }
                Step("routing") { try await probe.waitForCurrentExecution() }
            }
        }
        try await replace().ready()
        let bootstrap = replace()
        let deadline = TestDeadline("first step did not receive cancellation")
        while !(await probe.observedCancellation) {
            try deadline.check()
            await Task.yield()
        }
        #expect(bootstrap.state == .initializing)
        await probe.releaseFirst()
        try await bootstrap.ready()
        #expect(bootstrap.isReady)
        #expect(await probe.maximumActiveCount == 1)
        try await probe.waitUntilInactive()
        await app.stop()
    }

    @Test("Cancellation reports completion only after teardown returns",
          arguments: [Duration.zero, .milliseconds(5), .seconds(30)])
    func joinsTeardown(budget: Duration) async throws {
        let probe = ReplacementStepProbe()
        let boot = Hajime.start("app") { _ in
            Background(waitingUpTo: budget) {
                Step("slow") { try await probe.execute() }
            }
        }
        let beforeRelease = budget == .seconds(30)
        try await probe.waitForCurrentExecution()
        if beforeRelease {
            #expect(boot.state == .initializing)
        } else {
            try await boot.ready()
        }
        let joined = Task {
            await boot.stop()
        }
        let deadline = TestDeadline("missing cancellation")
        while !(await probe.observedCancellation) {
            try deadline.check()
            await Task.yield()
        }
        #expect(boot.state == .cancelled(.explicit))
        var replay = boot.progress.makeAsyncIterator()
        let active = try #require(await replay.next())
        switch (beforeRelease, active.phase) {
        case (true, .running), (false, .continuing): break
        default: Issue.record("Unexpected progress before teardown returned")
        }
        let repeated = Task {
            await boot.stop()
        }
        await probe.releaseFirst()
        await joined.value
        await repeated.value
        let terminal = try #require(await replay.next())
        if case .cancelled = terminal.phase {} else {
            Issue.record("Missing cancellation")
        }
    }

    private func waitForCompletion(of name: String, in cycle: Hajime.Cycle) async {
        for await item in cycle.progress where item.name == name && item.phase.isTerminal { return }
        Issue.record("Missing terminal phase for \(name)")
    }
}
