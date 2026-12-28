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

@Suite("Execution instrumentation")
struct InstrumentationTests {
    @Test("Cancellation during parallel cleanup ends the group and run as cancelled")
    func cancelDuringCleanup() async throws {
        let recorder = MeasurementRecorder()
        let active = Resumable<Void>("active")
        let hold = Resumable<Void>("hold")
        let cleanup = Resumable<CheckedContinuation<Void, Never>>("cleanup")
        let boot = Bootstrap(instrumentation: .measurements(recorder.record)) {
            Parallel {
                Step("request") {
                    active.resume()
                    do {
                        try await hold.value
                    } catch {
                        await withCheckedContinuation { cleanup.resume(returning: $0) }
                        throw error
                    }
                }
                Step("fail") {
                    try await active.value
                    throw InstrumentationFailure.sensitive("private")
                }
            }
        }
        boot.start()
        let finish = try await cleanup.value
        let reader = Task { try await boot.waitUntilReady() }
        let deadline = TestDeadline("missing readiness waiter")
        while boot.pendingReadinessCount == 0 {
            try deadline.check()
            await Task.yield()
        }
        let closing = Task { await boot.cancel() }
        await #expect(throws: CancellationReason.explicit) { try await reader.value }
        finish.resume()
        await closing.value

        let measurements = recorder.measurements
        #expect(measurements.first { $0.scope == .operation(step: "fail") }?.outcome ==
            .failed(errorType: "InstrumentationFailure"))
        #expect(measurements.first { $0.scope == .parallel }?.outcome == .cancelled)
        #expect(measurements.first { $0.scope == .bootstrap }?.outcome == .cancelled)
    }

    @Test("A scope traces each selected phase once, including an early callback and a retry")
    func scopedPhases() async throws {
        let recorder = MeasurementRecorder()
        let scope = Scope(instrumentation: .intervals { interval in
            guard interval.scope == .plan else { return nil }
            #expect(ExecutionOwner.current == nil)
            return { measurement in
                #expect(ExecutionOwner.current == nil)
                #expect(interval.name == "payment")
                #expect(interval.runID == measurement.runID)
                recorder.record(measurement)
            }
        })
        let release = Resumable<Void>("release")
        let first = scope.begin(Resumable<Int>("payment") {
            release
        } resume: { receipt in
            Step("capture") { #expect(receipt == 42) }
        }, policy: .reuse)
        let candidate = Resumable<Int>("payment") {
            Step("unused") {}
        }
        let selected = scope.begin(candidate, policy: .reuse)
        #expect(selected === first)
        selected.resume(returning: 42)
        release.resume()
        #expect(try await first.value == 42)
        // The unused candidate remains standalone and must not inherit the handler.
        candidate.resume(returning: 5)
        #expect(try await candidate.value == 5)

        let retry = scope.begin(Resumable<Int>("payment") { _ in
            Step("retry") { throw InstrumentationFailure.sensitive("private") }
        }, policy: .replace)
        retry.resume(returning: 7)
        await #expect(throws: InstrumentationFailure.self) { try await retry.value }
        await scope.cancel()
        let roots = recorder.measurements
        #expect(roots.map(\.stepNames) == [["release"], ["capture"], ["retry"]])
        #expect(Set(roots.map(\.runID)).count == 3)
        #expect(roots.map(\.outcome) == [.succeeded, .succeeded, .failed(errorType: "InstrumentationFailure")])
    }

    @Test("Replacing a scoped plan ends its trace before the next run and rejects closed work")
    func scopedReplacement() async throws {
        let recorder = MeasurementRecorder()
        let session = Scope(instrumentation: .measurements(recorder.record))
        let entered = Resumable<Void>("entered")
        let hold = Resumable<Void>("hold")
        let first = Task {
            try await session.submit(Plan("sync") {
                Step("first") {
                    entered.resume()
                    try await hold.value
                }
            }, policy: .replace).value
        }
        try await entered.value
        try await session.submit(Plan("sync") { Step("second") {} }, policy: .replace).value
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await session.cancel()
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
        #expect(Bootstrap.ready.name == "application")
    }

    @Test("Completed root and scheduling traces release their captures before background teardown")
    func releasesCompletedTraces() async throws {
        let releases = OSAllocatedUnfairLock(initialState: 0)
        let completions = OSAllocatedUnfairLock(initialState: 0)
        let held = Resumable<Void>("held")
        let boot = Bootstrap(instrumentation: .intervals { interval in
            guard interval.scope == .bootstrap || interval.scope == .scheduling else { return nil }
            let trace = TraceHandle(releases)
            return { _ in
                withExtendedLifetime(trace) { completions.withLock { $0 += 1 } }
            }
        }) {
            Background { held }
        }
        try await boot.startAndWait()
        #expect(boot.hasBackgroundWork)
        #expect(completions.withLock { $0 } == 2)
        #expect(releases.withLock { $0 } == 2)
        await boot.cancel()
    }

    @Test("Cycle errors retain their concrete diagnostic name")
    func concreteCycleName() {
        let error = Hajime.DependencyCycle()
        #expect(Hajime.Failure(error).errorType == "DependencyCycle")
        #expect(Instrumentation.Measurement.Outcome(error) == .failed(errorType: "DependencyCycle"))
    }

    @Test("Lifecycle events share the instrumentation run identifier")
    func correlatesTimingAndLifecycle() async throws {
        let recorder = MeasurementRecorder()
        let trace = OSAllocatedUnfairLock(initialState: String?.none)
        let bootstrap = Bootstrap(instrumentation: .measurements(recorder.record)) {
            Step("store") { trace.withLock { $0 = HajimeLogTrace.id } }
        }
        try await bootstrap.startAndWait()
        let boot = try #require(recorder.measurements.first { $0.scope == .bootstrap })
        #if DEBUG
        #expect(trace.withLock { $0 } == String(boot.runID.uuidString.prefix(8)))
        #else
        #expect(boot.outcome == .succeeded)
        #expect(trace.withLock { $0 } == nil)
        #endif
    }

    @Test("A successful run emits every orchestration boundary")
    func emitsCanonicalSuccessfulIntervals() async throws {
        let recorder = MeasurementRecorder()
        let pushToken = Resumable<String>("push-registration")
        let bootstrap = Bootstrap(
            "app-launch",
            instrumentation: .measurements(recorder.record)
        ) {
            Parallel {
                Step("configuration") {}
                Step("register-push") {
                    pushToken.resume(returning: "private-token")
                    _ = try await pushToken.value
                }
            }

            Background {
                Step("warm-cache", priority: .utility) {}
            }
        }

        try await bootstrap.startAndWait()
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
        let event = Resumable<Void>("cache-restored")
        let bootstrap = Bootstrap(
            instrumentation: .measurements(recorder.record)
        ) {
            Background(waitingUpTo: .milliseconds(5)) {
                Step("restore-cache") { try await event.value }
            }
        }

        bootstrap.start()
        let deadline = TestDeadline("event.pendingWaiterCount == 0")
        while event.pendingWaiterCount == 0 {
            try deadline.check()
            await Task.yield()
        }
        try await bootstrap.waitUntilReady()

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

        event.resume()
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

    @Test("Retries receive a new run identifier and consecutive attempt")
    func identifiesRetryAttempts() async throws {
        let recorder = MeasurementRecorder()
        let bootstrap = Bootstrap(
            "app-launch",
            instrumentation: .measurements(recorder.record)
        ) {
            Step("configuration") {}
        }

        try await bootstrap.startAndWait()
        try await bootstrap.startAndWait()

        let boots = recorder.measurements.filter { $0.scope == .bootstrap }
        #expect(boots.map(\.attempt) == [1, 2])
        #expect(Set(boots.map(\.runID)).count == 2)
    }

    @Test("Scheduling includes cooperative replacement delay")
    func measuresReplacementScheduling() async throws {
        let recorder = MeasurementRecorder()
        let probe = InstrumentationReplacementProbe()
        let bootstrap = Bootstrap(
            instrumentation: .measurements(recorder.record)
        ) {
            Step("configuration") {
                try await probe.execute()
            }
        }

        bootstrap.start()
        try await probe.waitUntilFirstStarted()
        bootstrap.start()
        try await Task.sleep(for: .milliseconds(10))
        await probe.finishFirst()
        try await bootstrap.waitUntilReady()

        let secondScheduling = try #require(
            recorder.measurements.first {
                $0.attempt == 2 && $0.scope == .scheduling
            }
        )
        #expect(secondScheduling.duration >= .milliseconds(5))
        #expect(secondScheduling.outcome == .succeeded)

        let firstBoot = try #require(
            recorder.measurements.first {
                $0.attempt == 1 && $0.scope == .bootstrap
            }
        )
        #expect(firstBoot.outcome == .cancelled)
    }

    @Test("A Void resumable contributes one named step including its continuation")
    func measuresEventAsOneStep() async throws {
        let recorder = MeasurementRecorder()
        let event = Resumable<Void>("unlock") { _ in
            Step("restore") {}
        }
        let boot = Bootstrap(instrumentation: .measurements(recorder.record)) { event }
        boot.start()
        event.resume()
        try await boot.waitUntilReady()
        let steps = recorder.measurements.filter {
            $0.scope == .step(name: "unlock", priority: .userInitiated)
        }
        #expect(steps.count == 1)
        #expect(steps.first?.stepNames == ["unlock"])
        #expect(event.state == .completed)
    }

    @Test("An idle cancellation does not consume an attempt")
    func countsExecutionsRatherThanCoordinatorGenerations() async throws {
        let recorder = MeasurementRecorder()
        let bootstrap = Bootstrap(
            instrumentation: .measurements(recorder.record)
        ) {
            Step("configuration") {}
        }

        await bootstrap.cancel()
        try await bootstrap.startAndWait()

        let boot = try #require(
            recorder.measurements.first { $0.scope == .bootstrap }
        )
        #expect(boot.attempt == 1)
    }

    @Test("Failures expose only the concrete error type")
    func redactsFailureDetails() async throws {
        let recorder = MeasurementRecorder()
        let bootstrap = Bootstrap(
            instrumentation: .measurements(recorder.record)
        ) {
            Step("secrets") {
                throw InstrumentationFailure.sensitive("do-not-record")
            }
        }

        await #expect(throws: InstrumentationFailure.self) {
            try await bootstrap.startAndWait()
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
        let bootstrap = Bootstrap(
            instrumentation: .measurements(recorder.record)
        ) {
            Step("configuration") {
                try await probe.hold()
            }
        }

        bootstrap.start()
        try await probe.waitUntilStarted()
        await bootstrap.cancel()

        await #expect(throws: CancellationReason.explicit) {
            try await bootstrap.waitUntilReady()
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
        let bootstrap = Bootstrap(
            instrumentation: .measurements(recorder.record)
        ) {
            Step("configuration") {}
        }

        try await bootstrap.startAndWait()

        #expect(recorder.measurements.contains { $0.scope == .bootstrap })
    }
}
