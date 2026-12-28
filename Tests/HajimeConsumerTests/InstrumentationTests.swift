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
import Hajime

private final class MeasurementRecorder: Sendable {
    typealias Measurement = Instrumentation.Measurement

    private let lock = OSAllocatedUnfairLock(initialState: [Measurement]())

    var measurements: [Measurement] {
        lock.withLock { $0 }
    }

    func record(_ measurement: Measurement) {
        lock.withLock { $0.append(measurement) }
    }

    func waitFor(
        _ predicate: @escaping @Sendable ([Measurement]) -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))

        while !lock.withLock({ predicate($0) }) {
            guard clock.now < deadline else { return false }
            await Task.yield()
        }
        return true
    }
}

private enum InstrumentationFailure: Error {
    case sensitive(String)
}

private actor InstrumentationCancellationProbe {
    private var started = false

    func hold() async throws {
        started = true
        try await Task.sleep(for: .seconds(10))
    }

    func waitUntilStarted() async throws {
        let deadline = TestDeadline("!started")
        while !started {
            try deadline.check()
            await Task.yield()
        }
    }
}

private actor InstrumentationReplacementProbe {
    private var executionCount = 0
    private var firstStarted = false
    private var mayFinishFirst = false

    func execute() async throws {
        executionCount += 1
        guard executionCount == 1 else { return }

        firstStarted = true
        let deadline = TestDeadline("!mayFinishFirst")
        while !mayFinishFirst {
            try deadline.check()
            await Task.yield()
        }
    }

    func waitUntilFirstStarted() async throws {
        let deadline = TestDeadline("!firstStarted")
        while !firstStarted {
            try deadline.check()
            await Task.yield()
        }
    }

    func finishFirst() {
        mayFinishFirst = true
    }
}

private final class TraceHandle: Sendable {
    let releases: OSAllocatedUnfairLock<Int>

    init(_ releases: OSAllocatedUnfairLock<Int>) {
        self.releases = releases
    }

    deinit { releases.withLock { $0 += 1 } }
}

@Suite("Execution instrumentation", .timeLimit(.minutes(1)))
@MainActor
struct InstrumentationTests {
    @Test("Prebuilt startup uses each cycle's instrumentation and name")
    func prebuiltStartup() async throws {
        let parent = MeasurementRecorder()
        let child = MeasurementRecorder()
        let plan = Plan("setup") { Step("load") {} }
        let app = Hajime.start("app", with: plan, instrumentation: .measurements(parent.record))
        try await app.ready()
        let session = app.spawn(.resident("session"), with: plan, instrumentation: .measurements(child.record))
        let account = session.spawn("account", with: plan)
        let payment = app.spawn(.ephemeral("payment"), with: plan, instrumentation: .measurements(child.record))
        try await session.ready()
        try await account.ready()
        try await payment.ready()
        await app.stop()

        #expect(parent.measurements.filter { $0.scope == .bootstrap }.map(\.name) == ["app"])
        let startups = child.measurements.filter { $0.scope == .bootstrap }
        #expect(startups.map(\.name).sorted() == ["account", "payment", "session"])
        #expect(Set(startups.map(\.runID)).count == 3)
        #expect(!child.measurements.contains { $0.scope == .plan })
    }

    @Test("Cancellation during parallel cleanup ends the group and run as cancelled")
    func cancelDuringCleanup() async throws {
        let recorder = MeasurementRecorder()
        let active = Gate()
        let hold = Gate()
        let cleanup = Gate()
        let release = Gate()
        let finish = Task { await release.wait() }
        let boot = Hajime.start("app", instrumentation: .measurements(recorder.record)) { _ in
            Parallel {
                Step("request") {
                    active.open()
                    do {
                        await hold.wait()
                        try Task.checkCancellation()
                    } catch {
                        cleanup.open()
                        await finish.value
                        throw error
                    }
                }
                Step("fail") {
                    await active.wait()
                    throw InstrumentationFailure.sensitive("private")
                }
            }
        }
        await cleanup.wait()
        let reader = Task { try await boot.ready() }
        let closing = Task { await boot.stop() }
        await #expect(throws: CancellationReason.explicit) { try await reader.value }
        release.open()
        await closing.value

        let measurements = recorder.measurements
        #expect(measurements.first { $0.scope == .operation(step: "fail") }?.outcome ==
            .failed(errorType: "InstrumentationFailure"))
        #expect(measurements.first { $0.scope == .parallel }?.outcome == .cancelled)
        #expect(measurements.first { $0.scope == .bootstrap }?.outcome == .cancelled)
    }

    @Test("Replacing a submitted plan ends its trace before the next run and rejects closed work")
    func submissionReplacement() async throws {
        let recorder = MeasurementRecorder()
        let session = Hajime.start("session", instrumentation: .measurements(recorder.record))
        let entered = Gate()
        let hold = Gate()
        let first = Task {
            try await session.submit(Plan("sync") {
                Step("first") {
                    entered.open()
                    await hold.wait()
                }
            }, policy: .replace).value
        }
        await entered.wait()
        try await session.submit(Plan("sync") { Step("second") {} }, policy: .replace).value
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await session.stop()
        await #expect(throws: CancellationReason.scopeEnded) { try await session.submit(Plan("closed") {}).value }
        let roots = recorder.measurements.filter { $0.scope == .plan }
        #expect(roots.map(\.name) == ["sync", "sync"])
        #expect(roots.map(\.outcome) == [.cancelled, .succeeded])
        #expect(Set(roots.map(\.runID)).count == 2)
    }

    @Test("Timing uses the enclosing plan name and leaves nested step names intact")
    func planNames() async throws {
        let recorder = MeasurementRecorder()
        let nested = Plan("nested") { Step("persist") {} }
        let outer = Plan("refresh") { nested }.when { true }
        try await outer.run(instrumentation: .measurements(recorder.record))
        let measurements = recorder.measurements
        #expect(measurements.contains { $0.scope == .plan })
        #expect(measurements.allSatisfy { $0.name == "refresh" })
        #expect(measurements.first?.stepNames == ["persist"])

        let unnamed = Plan {}
        try await unnamed.run(instrumentation: .measurements(recorder.record))
        #expect(recorder.measurements.last?.name == "plan")
    }

    @Test("Completed root and scheduling traces release their captures before background teardown")
    func releasesCompletedTraces() async throws {
        let releases = OSAllocatedUnfairLock(initialState: 0)
        let completions = OSAllocatedUnfairLock(initialState: 0)
        let held = Gate()
        let boot = Hajime.start("app", instrumentation: .intervals { interval in
            guard interval.scope == .bootstrap || interval.scope == .scheduling else { return nil }
            let trace = TraceHandle(releases)
            return { _ in
                withExtendedLifetime(trace) { completions.withLock { $0 += 1 } }
            }
        }) { _ in
            Background { Step("held") { await held.wait() } }
        }
        try await boot.ready()
        #expect(completions.withLock { $0 } == 2)
        #expect(releases.withLock { $0 } == 2)
        await boot.stop()
    }

    @Test("A successful run emits every orchestration boundary")
    func emitsCanonicalSuccessfulIntervals() async throws {
        let recorder = MeasurementRecorder()
        let owner = Hajime.start("owner")
        let pushToken = owner.spawn(.ephemeral("push-registration", String.self))
        let bootstrap = Hajime.start(
            "app-launch",
            instrumentation: .measurements(recorder.record)
        ) { _ in
            Parallel {
                Step("configuration") {}
                Step("register-push") {
                    pushToken.finish(with: .success("private-token"))
                    _ = try await pushToken.value
                }
            }

            Background {
                Step("warm-cache", priority: .utility) {}
            }
        }

        try await bootstrap.ready()
        let receivedStep = await recorder.waitFor { measurements in
            measurements.contains {
                $0.scope == .background(steps: ["warm-cache"])
            }
        }
        #expect(receivedStep)

        let measurements = recorder.measurements
        let runIDs = Set(measurements.map(\.runID))
        #expect(runIDs.count == 1)
        #expect(measurements.allSatisfy { $0.name == "app-launch" })
        #expect(measurements.allSatisfy { $0.attempt == 1 })
        #expect(measurements.allSatisfy { $0.startOffset >= .zero })
        #expect(measurements.allSatisfy { $0.duration >= .zero })
        #expect(measurements.allSatisfy { $0.outcome == .succeeded })

        #expect(measurements.count(where: { $0.scope == .bootstrap }) == 1)
        #expect(measurements.count(where: { $0.scope == .scheduling }) == 1)
        #expect(measurements.count(where: { $0.scope == .parallel }) == 1)
        #expect(measurements.count(where: {
            $0.scope == .background(steps: ["warm-cache"])
        }) == 1)
        #expect(measurements.count(where: { measurement in
            if case .step = measurement.scope { return true }
            return false
        }) == 3)
        #expect(measurements.count(where: { measurement in
            if case .operation = measurement.scope { return true }
            return false
        }) == 3)
    }

    @Test("A readiness budget separates release from eventual completion")
    func measuresReadinessDemotion() async throws {
        let recorder = MeasurementRecorder()
        let event = Gate()
        let bootstrap = Hajime.start(
            "app", instrumentation: .measurements(recorder.record)
        ) { _ in
            Background(waitingUpTo: .milliseconds(5)) {
                Step("restore-cache") { await event.wait() }
            }
        }

        for await item in bootstrap.progress {
            if case .continuing = item.phase { break }
        }
        try await bootstrap.ready()

        let budget = try #require(
            recorder.measurements.first {
                $0.scope == .readinessBudget(steps: ["restore-cache"])
            }
        )
        #expect(budget.outcome == .releasedReadiness)
        #expect(!recorder.measurements.contains {
            $0.scope == .step(
                name: "restore-cache",
                priority: .userInitiated
            )
        })

        event.open()
        let completed = await recorder.waitFor { measurements in
            measurements.contains {
                $0.scope == .background(steps: ["restore-cache"])
                    && $0.outcome == .succeeded
            }
        }
        #expect(completed)
        #expect(recorder.measurements.contains {
            $0.scope == .step(
                name: "restore-cache",
                priority: .userInitiated
            ) && $0.outcome == .succeeded
        })
    }

    @Test("Replacement starts a distinct run after cooperative cleanup")
    func measuresReplacementScheduling() async throws {
        let recorder = MeasurementRecorder()
        let probe = InstrumentationReplacementProbe()
        let app = Hajime.start("app", instrumentation: .measurements(recorder.record))
        func replace() -> Hajime.Cycle {
            app.spawn(.resident("services"), policy: .replace) { _ in
                Step("configuration") { try await probe.execute() }
            }
        }

        _ = replace()
        try await probe.waitUntilFirstStarted()
        let replacement = replace()
        try await Task.sleep(for: .milliseconds(10))
        await probe.finishFirst()
        try await replacement.ready()
        let roots = recorder.measurements.filter { $0.scope == .bootstrap }
        #expect(roots.map(\.attempt) == [1, 1])
        #expect(roots.map(\.outcome) == [.cancelled, .succeeded])
        #expect(Set(roots.map(\.runID)).count == 2)
        let scheduling = try #require(recorder.measurements.first {
            $0.runID == roots.last?.runID && $0.scope == .scheduling
        })
        #expect(scheduling.duration >= .milliseconds(5))
        #expect(scheduling.outcome == .succeeded)
        await app.stop()
    }

    @Test("An ephemeral wait contributes one named step")
    func measuresEventAsOneStep() async throws {
        let recorder = MeasurementRecorder()
        let app = Hajime.start("app")
        let event = app.spawn(.ephemeral("unlock"))
        let boot = app.spawn(.resident("session"), instrumentation: .measurements(recorder.record)) { _ in
            event.wait
        }
        event.finish()
        try await boot.ready()
        let steps = recorder.measurements.filter {
            $0.scope == .step(name: "unlock", priority: .userInitiated)
        }
        #expect(steps.count == 1)
        #expect(steps.first?.stepNames == ["unlock"])
        #expect(event.state == .finished)
        await app.stop()
    }

    @Test("Failures expose only the concrete error type")
    func redactsFailureDetails() async throws {
        let recorder = MeasurementRecorder()
        let bootstrap = Hajime.start(
            "app", instrumentation: .measurements(recorder.record)
        ) { _ in
            Step("secrets") {
                throw InstrumentationFailure.sensitive("do-not-record")
            }
        }

        await #expect(throws: InstrumentationFailure.self) {
            try await bootstrap.ready()
        }

        let failures = recorder.measurements.compactMap { measurement in
            if case .failed(let errorType) = measurement.outcome {
                return errorType
            }
            return nil
        }
        #expect(failures.count == 3)
        #expect(failures.allSatisfy {
            $0.contains("InstrumentationFailure")
                && !$0.contains("do-not-record")
        })
    }

    @Test("Cancellation is classified consistently at every active boundary")
    func classifiesCancellation() async throws {
        let recorder = MeasurementRecorder()
        let probe = InstrumentationCancellationProbe()
        let bootstrap = Hajime.start(
            "app", instrumentation: .measurements(recorder.record)
        ) { _ in
            Step("configuration") {
                try await probe.hold()
            }
        }

        try await probe.waitUntilStarted()
        await bootstrap.stop()

        await #expect(throws: CancellationReason.explicit) {
            try await bootstrap.ready()
        }
        let receivedRoot = await recorder.waitFor { measurements in
            measurements.contains { $0.scope == .bootstrap }
        }
        #expect(receivedRoot)

        let cancelledScopes: [Instrumentation.Measurement.Scope] =
            recorder.measurements.compactMap { measurement in
                guard measurement.outcome == .cancelled else { return nil }
                return measurement.scope
            }
        #expect(cancelledScopes.contains(.bootstrap))
        #expect(cancelledScopes.contains(.step(
            name: "configuration",
            priority: .userInitiated
        )))
        #expect(cancelledScopes.contains(.operation(step: "configuration")))
    }

    @Test("The root measurement is delivered before readiness returns")
    func deliversRootSynchronously() async throws {
        let recorder = MeasurementRecorder()
        let bootstrap = Hajime.start(
            "app", instrumentation: .measurements(recorder.record)
        ) { _ in
            Step("configuration") {}
        }

        try await bootstrap.ready()

        #expect(recorder.measurements.contains { $0.scope == .bootstrap })
    }
}
