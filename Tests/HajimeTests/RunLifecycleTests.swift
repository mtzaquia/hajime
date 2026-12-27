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
import os
import Testing
@testable import Hajime

private struct FixtureFailure: Error {
    let detail = "never log this"
}

@Suite("Reusable plans")
struct RunLifecycleTests {
    @Test("Conditions are evaluated at the step, short-circuit and skip every requirement")
    func perRunConditions() async throws {
        let event = Resumable<Int>("callback")
        let enabled = OSAllocatedUnfairLock(initialState: false)
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let boot = Bootstrap(instrumentation: .measurements { measurement in
            if case .step = measurement.scope { events.withLock { $0.append("measured") } }
        }) {
            Background(waitingUpTo: .seconds(2)) {
                Step("session") {
                    events.withLock { $0.append("operation") }
                    event.resume(returning: 42)
                    let value = try await event.value
                    events.withLock { $0.append(String(value)) }
                }
                .when { @MainActor in enabled.withLock { $0 } }
                .when {
                    events.withLock { $0.append("condition") }
                    return true
                }
            }
        }
        var progress = boot.progress.makeAsyncIterator()
        try await boot.startAndWait()
        let skipped = try #require(await progress.next())
        guard case .skipped = skipped.phase else {
            Issue.record("Expected a skip")
            return
        }
        #expect(events.withLock { $0.isEmpty })
        #expect(event.pendingWaiterCount == 0)
        enabled.withLock { $0 = true }
        try await boot.startAndWait()
        let running = try #require(await progress.next())
        #expect(running.attempt == 2)
        #expect(running.id == skipped.id)
        #expect(events.withLock { $0 } == ["condition", "operation", "42", "measured"])
    }

    @Test("Plan metadata follows declaration order and preserves duplicate occurrences")
    func introspection() async throws {
        let step = Step("same") {}.when { false }
        let child = Plan {
            step
            Step("nested") {}
        }
        let boot = Bootstrap(instrumentation: .intervals { interval in
            #expect(interval.stepNames == ["same", "nested", "same", "last"])
            return { measurement in
                #expect(measurement.stepNames == interval.stepNames)
            }
        }) {
            Parallel {
                child
                step
            }
            Step("last") {}
        }
        try await boot.startAndWait()
    }

    @Test("A step that recovers locally succeeds before the next step starts")
    func localRecovery() async throws {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let event = Resumable<Int>("value")
        event.resume(throwing: FixtureFailure())
        let boot = Bootstrap {
            Step("flags") {
                do {
                    _ = try await event.value
                } catch ExecutionError<any Error>.failed(is FixtureFailure) {
                    events.withLock { $0.append("fallback") }
                }
            }
            Step("route") { events.withLock { $0.append("route") } }
        }
        try await boot.startAndWait()
        #expect(events.withLock { $0 } == ["fallback", "route"])
        #expect(boot.nonFatalFailures.isEmpty)
        var replay = boot.progress.makeAsyncIterator()
        let progress = try #require(await replay.next())
        guard case .succeeded = progress.phase else {
            Issue.record("Expected success after recovery")
            return
        }
    }

    @Test("Cancellation stops the sequence")
    func cancellation() async {
        let boot = Bootstrap {
            Step("cancel") { throw CancellationError() }
            Step("unexpected") { Issue.record("Continued after cancellation") }
        }
        await expectExecutionError(.cancelled(.explicit)) { try await boot.startAndWait() }
        #expect(boot.state == .cancelled)
        #expect(boot.nonFatalFailures.isEmpty)
    }

    @Test("Released failures are available even with instrumentation disabled",
          arguments: [Duration.zero, .milliseconds(2)])
    func containedFailure(budget: Duration) async throws {
        let first = Resumable<Void>("upload")
        let current = OSAllocatedUnfairLock(initialState: first)
        let boot = Bootstrap(instrumentation: .disabled) {
            Background(waitingUpTo: budget) {
                Step("upload") { try await current.withLock { $0 }.value }
            }
        }
        try await boot.startAndWait()
        first.resume(throwing: FixtureFailure())
        let deadline = TestDeadline("missing contained failure")
        while boot.nonFatalFailures.isEmpty {
            try deadline.check()
            await Task.yield()
        }
        #expect(boot.nonFatalFailures.count == 1)
        let item = try #require(boot.nonFatalFailures.first)
        #expect(item.name == "upload")
        #expect(item.attempt == 1)
        #expect(item.failure.error is FixtureFailure)
        var replay = boot.progress.makeAsyncIterator()
        let event = try #require(await replay.next())
        #expect(event.id == item.stepID)
        guard case .failed = event.phase else {
            Issue.record("Expected a failed step")
            return
        }
        #expect(boot.isReady)
        let warning = HajimeWarning.nonFatalFailure(
            step: "upload", attempt: 1, errorType: hajimeErrorType(FixtureFailure())
        ).message
        #expect(warning.contains("FixtureFailure"))
        #expect(!warning.contains("never log this"))
        let next = Resumable<Void>("upload")
        current.withLock { $0 = next }
        try await boot.startAndWait()
        #expect(boot.nonFatalFailures.isEmpty)
        next.resume()
    }

    @Test("An app-owned token survives bootstrap cancellation and replacement")
    func sharedToken() async throws {
        let token = Resumable<Int>("token")
        let values = OSAllocatedUnfairLock(initialState: [Int]())
        let boot = Bootstrap {
            Step("register") {
                let value = try await token.value
                values.withLock { $0.append(value) }
            }
        }
        boot.start()
        let deadline = TestDeadline("missing initial waiter")
        while token.pendingWaiterCount == 0 {
            try deadline.check()
            await Task.yield()
        }
        await boot.cancel()
        token.resume(returning: 8)
        try await boot.startAndWait()
        token.resume(returning: 99)
        try await boot.startAndWait()
        #expect(values.withLock { $0 } == [8, 8])
    }

    @Test("Cancelling a step can synchronously reenter the coordinator")
    func reentrantCancellation() async throws {
        let owner = OSAllocatedUnfairLock(initialState: Bootstrap?.none)
        defer { owner.withLock { $0 = nil } }
        let started = OSAllocatedUnfairLock(initialState: false)
        let boot = Bootstrap {
            Step("cancel") {
                try await withTaskCancellationHandler {
                    started.withLock { $0 = true }
                    try await Task.sleep(for: .seconds(5))
                } onCancel: {
                    _ = owner.withLock { $0 }?.state
                }
            }
        }
        owner.withLock { $0 = boot }
        boot.start()
        let deadline = TestDeadline("step has not started")
        while !started.withLock({ $0 }) {
            try deadline.check()
            await Task.yield()
        }
        await boot.cancel()
        #expect(boot.state == .cancelled)
    }

    @Test("A readiness step works before start and after readiness")
    func readinessStep() async throws {
        let boot = Bootstrap {}
        let trace = OSAllocatedUnfairLock(initialState: [String]())
        let plan = Plan {
            Step("received") { trace.withLock { $0.append("received") } }
            boot.readiness
            Step("open") { trace.withLock { $0.append("open") } }
        }
        let cold = Task { try await plan.run() }
        let deadline = TestDeadline("missing incoming link")
        while trace.withLock({ $0.isEmpty }) {
            try deadline.check()
            await Task.yield()
        }
        #expect(boot.state == .idle)
        boot.start()
        try await cold.value
        try await plan.run()
        #expect(trace.withLock { $0 } == ["received", "open", "received", "open"])
        await boot.cancel()
        await expectExecutionError(.cancelled(.explicit)) { try await plan.run() }
    }

    @Test("Direct self-dependencies fail even through a nested plan")
    func rejectsCycle() async throws {
        let owner = OSAllocatedUnfairLock(initialState: Bootstrap?.none)
        defer { owner.withLock { $0 = nil } }
        let boot = Bootstrap {
            Step("cycle") {
                let current = try #require(owner.withLock { $0 })
                try await Plan { current.readiness }.run()
            }
        }
        owner.withLock { $0 = boot }
        await expectExecutionError(.dependencyCycle) { try await boot.startAndWait() }
    }

    @Test("Ready previews are independent")
    func readyPreviews() async throws {
        let boot = Bootstrap.ready
        let separate = Bootstrap.ready
        try await boot.waitUntilReady()
        await boot.cancel()
        #expect(boot.state == .cancelled)
        #expect(separate.isReady)
    }

    @Test("A skipped plan short-circuits and reports every nested occurrence")
    func conditionalPlan() async throws {
        let enabled = OSAllocatedUnfairLock(initialState: false)
        let count = OSAllocatedUnfairLock(initialState: 0)
        let child = Plan {
            Parallel {
                Step("a") { count.withLock { $0 += 1 } }
                Plan { Step("b") { count.withLock { $0 += 1 } } }
            }
        }.when { @MainActor in enabled.withLock { $0 } }
         .when { count.withLock { $0 += 1 }; return true }
        let boot = Bootstrap { child }
        var progress = boot.progress.makeAsyncIterator()
        try await boot.startAndWait()
        for name in ["a", "b"] {
            let item = try #require(await progress.next())
            #expect(item.name == name)
            guard case .skipped = item.phase else { Issue.record("Expected a skip"); return }
        }
        #expect(count.withLock { $0 } == 0)
        enabled.withLock { $0 = true }
        try await boot.startAndWait()
        #expect(count.withLock { $0 } == 3)
    }

    @Test("A step can request cancellation without joining itself or cancelling its replacement",
          arguments: [false, true])
    func cancellationInsideStep(replace: Bool) async throws {
        let owner = OSAllocatedUnfairLock(initialState: Bootstrap?.none)
        defer { owner.withLock { $0 = nil } }
        let entered = OSAllocatedUnfairLock(initialState: false)
        let boot = Bootstrap {
            Step("self-cancel") {
                guard !entered.withLock({ previous in
                    defer { previous = true }
                    return previous
                }) else { return }
                if replace {
                    let deadline = TestDeadline("missing replacement")
                    while !Task.isCancelled {
                        try deadline.check()
                        await Task.yield()
                    }
                }
                await owner.withLock { $0 }?.cancel()
            }
        }
        owner.withLock { $0 = boot }
        boot.start()
        if replace {
            let deadline = TestDeadline("first attempt never started")
            while !entered.withLock({ $0 }) {
                try deadline.check()
                await Task.yield()
            }
            boot.start()
            try await boot.waitUntilReady()
            #expect(boot.isReady)
        } else {
            await expectExecutionError(.cancelled(.explicit)) { try await boot.waitUntilReady() }
            await boot.cancel()
            #expect(boot.state == .cancelled)
        }
    }

    @Test("Concurrent runs of a standalone plan have independent waiters and timing")
    func independentRuns() async throws {
        let event = Resumable<Void>("callback")
        let roots = OSAllocatedUnfairLock(initialState: [BootInstrumentation.Measurement]())
        let timing = BootInstrumentation.measurements { measurement in
            #expect(measurement.scope != .scheduling)
            if measurement.scope == .plan { roots.withLock { $0.append(measurement) } }
        }
        let plan = Plan { Step("receive") { try await event.value } }
        let first = Task { try await plan.run(instrumentation: timing) }
        let second = Task { try await plan.run(instrumentation: timing) }
        let deadline = TestDeadline("missing plan waiters")
        while event.pendingWaiterCount < 2 {
            try deadline.check()
            await Task.yield()
        }
        first.cancel()
        await expectExecutionError(.cancelled(.reader)) { try await first.value }
        #expect(event.pendingWaiterCount == 1)
        event.resume()
        try await second.value
        let results = roots.withLock { $0 }
        #expect(results.map(\.outcome) == [.cancelled, .succeeded])
        #expect(Set(results.map(\.runID)).count == 2)
        #expect(results.allSatisfy { $0.stepNames == ["receive"] })
    }

    @Test("Overlapping identical intervals return to the exact handler that started them")
    func intervals() async throws {
        let active = OSAllocatedUnfairLock(initialState: Set<UUID>())
        let finished = OSAllocatedUnfairLock(initialState: [BootInstrumentation.Measurement]())
        let boot = Bootstrap(instrumentation: .intervals { interval in
            let id = UUID()
            _ = active.withLock { $0.insert(id) }
            return { measurement in
                #expect(active.withLock { $0.remove(id) } != nil)
                #expect(measurement.scope == interval.scope)
                #expect(measurement.runID == interval.runID)
                #expect(measurement.attempt == interval.attempt)
                #expect(measurement.startOffset == interval.startOffset)
                finished.withLock { $0.append(measurement) }
            }
        }) {
            Parallel {
                for _ in 0..<8 {
                    Background {
                        Step("repeated") {
                            #expect(!active.withLock { $0.isEmpty })
                            throw FixtureFailure()
                        }
                    }
                }
            }
        }
        try await boot.startAndWait()
        let deadline = TestDeadline("missing background intervals")
        while boot.hasBackgroundWork {
            try deadline.check()
            await Task.yield()
        }
        #expect(active.withLock { $0.isEmpty })
        #expect(finished.withLock { $0.count } == 27)
        #expect(boot.nonFatalFailures.count == 8)
    }
}

extension Bootstrap {
    func startAndWait() async throws {
        start()
        try await waitUntilReady()
    }
}
