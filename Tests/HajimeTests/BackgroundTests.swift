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
@testable import Hajime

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

@Suite("Background groups")
struct BackgroundTests {
    @Test("A failing parallel sibling cancels a budgeted driver before cleanup finishes")
    func cancelBudgetedBranch() async throws {
        let active = Resumable<Void>("active")
        let cleanup = ReplacementStepProbe()
        let commit = Resumable<Void>("commit")
        let cancelledBudget = Resumable<Void>("cancelled-budget")
        let boot = Bootstrap(instrumentation: .measurements { measurement in
            if case .readinessBudget = measurement.scope, measurement.outcome == .cancelled {
                cancelledBudget.resume()
            }
        }) {
            Parallel {
                Background(waitingUpTo: .seconds(30)) {
                    active
                    Step("commit") { commit.resume() }
                }
                Step("cleanup") { try await cleanup.execute() }
                Step("fail") {
                    try await cleanup.waitForCurrentExecution()
                    let deadline = TestDeadline("missing background wait")
                    while active.pendingWaiterCount == 0 {
                        try deadline.check()
                        await Task.yield()
                    }
                    throw BackgroundFailure.expected
                }
            }
        }
        boot.start()
        try await cancelledBudget.value
        // Resume before the third branch can finish unwinding.
        active.resume()
        let deadline = TestDeadline("background driver kept running")
        while boot.hasBackgroundWork {
            try deadline.check()
            await Task.yield()
        }
        await cleanup.releaseFirst()
        await #expect(throws: BackgroundFailure.self) { try await boot.waitUntilReady() }
        #expect(commit.state == .awaitingResume)
    }

    @Test("An observed failure wins over a deadline inside a measurement callback")
    func failureBeforeTelemetry() async {
        let feed = BootProgressFeed()
        let group = BackgroundGroup(attempt: 1, progress: feed, budget: .seconds(1))
        let timing = RunInstrumentation(
            name: "launch", attempt: 1, configuration: .measurements { measurement in
                switch measurement.scope {
                case .operation, .step:
                    // Simulate the timer firing synchronously, without sleeping or blocking.
                    #expect(!group.release())
                default: break
                }
            }, stepNames: ["failure"]
        )
        var context = ExecutionContext(instrumentation: timing, boot: .init(
            id: BootRunID(ownerID: UUID(), attempt: 1), progress: feed,
            tasks: BootTasks(name: "launch", attempt: 1), stepCount: 1
        ))
        context.group = group
        await #expect(throws: BackgroundFailure.self) {
            try await context.execute(Step("failure") { throw BackgroundFailure.expected })
        }
        #expect(feed.failures.isEmpty)
    }

    @Test("An immediate background step releases readiness and keeps running")
    func immediatelyReleasesReadiness() async throws {
        let trace = StepTrace()
        let bootstrap = Bootstrap {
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

        try await bootstrap.startAndWait()

        #expect(bootstrap.isReady)
        #expect(await trace.events == [
            "warm-cache-started",
            "ready-chain-finished",
        ])
        #expect(bootstrap.hasBackgroundWork)

        await trace.release()
        try await waitForBackgroundWork(on: bootstrap)
        #expect(await trace.executionCount == 1)
        #expect(await trace.events.last == "warm-cache-finished")
    }

    @Test("A late failure is contained after immediate readiness release")
    func containsImmediateFailure() async throws {
        let event = Resumable<Void>("release-failure")
        let bootstrap = Bootstrap {
            Background {
                Step("eventually-fails") {
                    try await event.value
                    throw BackgroundFailure.expected
                }
            }
        }

        try await bootstrap.startAndWait()
        #expect(bootstrap.state == .ready)

        event.resume()
        try await waitForBackgroundWork(on: bootstrap)
        #expect(bootstrap.state == .ready)
    }

    @Test("Post-readiness observation preserves the step priority")
    func preservesStepPriority() async throws {
        let probe = StepPriorityProbe()
        let bootstrap = Bootstrap {
            Background {
                Step("warm-cache", priority: .utility) {
                    try await probe.holdAndRecordPriority()
                }
            }
        }

        bootstrap.start()
        try await probe.waitUntilStarted()
        try await bootstrap.waitUntilReady()
        for _ in 0..<10 {
            await Task.yield()
        }
        await probe.release()
        let priority = try await probe.waitForPriority()
        try await waitForBackgroundWork(on: bootstrap)

        #expect(priority == .utility)
    }

    @Test("Completion before the budget behaves like a blocking step")
    func completesBeforeBudget() async throws {
        let trace = StepTrace()
        let bootstrap = Bootstrap {
            Background(waitingUpTo: .seconds(1)) {
                Step("configuration") {
                    await trace.append("configuration")
                }
            }

            Step("routing") {
                await trace.append("routing")
            }
        }

        try await bootstrap.startAndWait()

        #expect(await trace.events == ["configuration", "routing"])
        #expect(!bootstrap.hasBackgroundWork)
    }

    @Test("Failure before the budget still fails boot")
    func propagatesFailureBeforeBudget() async throws {
        let bootstrap = Bootstrap {
            Background(waitingUpTo: .seconds(1)) {
                Step("configuration") {
                    throw BackgroundFailure.expected
                }
            }
        }

        await #expect(throws: BackgroundFailure.self) {
            try await bootstrap.startAndWait()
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
        let bootstrap = Bootstrap {
            Background(waitingUpTo: .milliseconds(5)) {
                Step("restore-content") {
                    try await trace.hold("restore-content")
                }
            }

            Step("routing") {
                await trace.append("routing")
            }
        }

        try await bootstrap.startAndWait()

        #expect(bootstrap.isReady)
        // Dispatch can take longer than the budget. The sequence must
        // advance without waiting for the operation to finish in either order.
        try await trace.waitForEvent("restore-content-started")
        #expect(await trace.executionCount == 1)
        #expect(await trace.events.contains("routing"))
        #expect(bootstrap.hasBackgroundWork)

        await trace.release()
        try await waitForBackgroundWork(on: bootstrap)
        #expect(await trace.executionCount == 1)
        #expect(await trace.events.last == "restore-content-finished")
    }

    @Test("Failure after budget expiry does not revoke readiness")
    func containsFailureAfterBudget() async throws {
        let event = Resumable<Void>("release-failure")
        let bootstrap = Bootstrap {
            Background(waitingUpTo: .milliseconds(5)) {
                Step("eventually-fails") {
                    try await event.value
                    throw BackgroundFailure.expected
                }
            }
        }

        try await bootstrap.startAndWait()
        #expect(bootstrap.state == .ready)

        event.resume()
        try await waitForBackgroundWork(on: bootstrap)
        #expect(bootstrap.state == .ready)
        var replay = bootstrap.progress.makeAsyncIterator()
        let failed = try #require(await replay.next())
        #expect(failed.isNonFatalFailure)
        #expect(bootstrap.nonFatalFailures.map(\.stepID) == [failed.id])
    }

    @Test("A failure before release stays fatal while a sibling tears down")
    func failureBeforeRelease() async throws {
        let probe = ReplacementStepProbe()
        let boot = Bootstrap {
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
        boot.start()
        let deadline = TestDeadline("sibling was not cancelled")
        while !(await probe.observedCancellation) {
            try deadline.check()
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(250))
        #expect(boot.state == .booting(attempt: 1))
        await probe.releaseFirst()
        await #expect(throws: BackgroundFailure.self) { try await boot.waitUntilReady() }
        #expect(boot.nonFatalFailures.isEmpty)
    }

    @Test("A shared budget releases the sequence while the same group keeps running")
    func sharedBudget() async throws {
        let first = Resumable<Void>("first")
        let second = Resumable<Void>("second")
        let trace = StepTrace()
        let bootstrap = Bootstrap {
            Background(waitingUpTo: .milliseconds(5)) {
                Step("one") { try await first.value }
                Step("two") {
                    await trace.append("two")
                    try await second.value
                }
                Step("three") { await trace.append("three") }
            }
            Step("required") { await trace.append("required") }
        }
        try await bootstrap.startAndWait()
        #expect(await trace.events == ["required"])
        first.resume()
        try await waitForWaiters(1, on: second)
        second.resume(throwing: BackgroundFailure.expected)
        try await waitForBackgroundWork(on: bootstrap)
        #expect(await trace.events == ["required", "two"])
        #expect(bootstrap.nonFatalFailures.map(\.name) == ["two"])
        #expect(bootstrap.isReady)
    }

    @Test("Parallel branches can release independently", arguments: [Duration.zero, .milliseconds(-1)])
    func independentBudgets(immediate: Duration) async throws {
        let fast = Resumable<Void>("fast")
        let slow = Resumable<Void>("slow")
        let bootstrap = Bootstrap {
            Parallel {
                Background(waitingUpTo: immediate) { slow }
                Background(waitingUpTo: .seconds(10)) { fast }
            }
        }
        bootstrap.start()
        try await waitForWaiters(1, on: slow)
        try await waitForWaiters(1, on: fast)
        #expect(!bootstrap.isReady)
        fast.resume()
        try await bootstrap.waitUntilReady()
        #expect(slow.pendingWaiterCount == 1)
        await bootstrap.cancel()
        #expect(slow.pendingWaiterCount == 0)
    }

    @Test("Cancelling after readiness cancels an outstanding callback wait")
    func cancelsOutstandingWait() async throws {
        let event = Resumable<Void>("push-registration")
        let bootstrap = Bootstrap {
            Background(waitingUpTo: .milliseconds(5)) {
                event
            }
        }

        bootstrap.start()
        try await waitForWaiters(1, on: event)
        try await bootstrap.waitUntilReady()
        await bootstrap.cancel()

        try await waitForWaiters(0, on: event)
        try await waitForBackgroundWork(on: bootstrap)
        #expect(bootstrap.state == .cancelled)
    }

    @Test("Releasing Bootstrap cancels its outstanding step")
    func cancellationFollowsBootstrapOwnership() async throws {
        let trace = StepTrace()
        var bootstrap: Bootstrap? = Bootstrap {
            Background {
                Step("warm-cache") {
                    try await trace.hold("warm-cache")
                }
            }
        }

        try await bootstrap?.startAndWait()
        try await trace.waitForEvent("warm-cache-started")
        bootstrap = nil
        try await trace.waitForCancellation()

        #expect(await trace.events.contains("warm-cache-cancelled"))
    }

    @Test("Replacement waits for released steps to return")
    func joinsReleasedStepsBeforeReplacement() async throws {
        let probe = ReplacementStepProbe()
        let bootstrap = Bootstrap {
            Background {
                Step("warm-cache") {
                    try await probe.execute()
                }
            }

            Step("routing") {
                try await probe.waitForCurrentExecution()
            }
        }

        try await bootstrap.startAndWait()
        bootstrap.start()
        let deadline = TestDeadline("first step did not receive cancellation")
        while !(await probe.observedCancellation) {
            try deadline.check()
            await Task.yield()
        }
        #expect(bootstrap.state == .booting(attempt: 2))
        await probe.releaseFirst()
        try await bootstrap.waitUntilReady()
        #expect(bootstrap.isReady)
        #expect(await probe.maximumActiveCount == 1)
        try await probe.waitUntilInactive()
    }

    @Test("Cancellation reports completion only after teardown returns",
          arguments: [Duration.zero, .milliseconds(5), .seconds(30)])
    func joinsTeardown(budget: Duration) async throws {
        let probe = ReplacementStepProbe()
        let boot = Bootstrap {
            Background(waitingUpTo: budget) {
                Step("slow") { try await probe.execute() }
            }
        }
        let beforeRelease = budget == .seconds(30)
        boot.start()
        try await probe.waitForCurrentExecution()
        if beforeRelease {
            #expect(boot.state == .booting(attempt: 1))
        } else {
            try await boot.waitUntilReady()
        }
        let joined = Task {
            await boot.cancel()
            #expect(!boot.hasBackgroundWork)
        }
        let deadline = TestDeadline("missing cancellation")
        while !(await probe.observedCancellation) {
            try deadline.check()
            await Task.yield()
        }
        #expect(boot.state == .cancelled)
        var replay = boot.progress.makeAsyncIterator()
        let active = try #require(await replay.next())
        switch (beforeRelease, active.phase) {
        case (true, .running), (false, .continuing): break
        default: Issue.record("Unexpected progress before teardown returned")
        }
        let repeated = Task {
            await boot.cancel()
            #expect(!boot.hasBackgroundWork)
        }
        await probe.releaseFirst()
        await joined.value
        await repeated.value
        let terminal = try #require(await replay.next())
        if case .cancelled = terminal.phase {} else {
            Issue.record("Missing cancellation")
        }
    }

    private func waitForWaiters<Value: Sendable>(
        _ count: Int,
        on event: Resumable<Value>
    ) async throws {
        let deadline = TestDeadline("event.pendingWaiterCount != count")
        while event.pendingWaiterCount != count {
            try deadline.check()
            await Task.yield()
        }
    }

    private func waitForBackgroundWork(
        on bootstrap: Bootstrap
    ) async throws {
        let deadline = TestDeadline("bootstrap.hasBackgroundWork")
        while bootstrap.hasBackgroundWork {
            try deadline.check()
            await Task.yield()
        }
    }
}
