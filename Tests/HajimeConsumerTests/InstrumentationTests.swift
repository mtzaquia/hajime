import Foundation
import Hajime
import Testing
import os

@Test @MainActor func typeFilterMatchesReplacementsAndExcludesSameNamedDefinitions() async throws {
    enum OtherFeature {
        struct Session: Resident {}
    }
    let matches = OSAllocatedUnfairLock(initialState: [ExecutionInfo]())
    let app = Hajime.start(
        Root(),
        instrumentation: .measurements { measurement in
            guard measurement.scope == .startup, measurement.execution.is(Session.self) else { return }
            matches.withLock { $0.append(measurement.execution) }
        })
    let first = app.spawn(Session())
    try await first.ready()
    let other = app.spawn(OtherFeature.Session())
    try await other.ready()
    let replacement = app.spawn(Session())
    try await replacement.ready()
    await app.stop()

    #expect(first.info.name == other.info.name)
    #expect(other.info.is(OtherFeature.Session.self))
    #expect(first.info.id != replacement.info.id)
    #expect(matches.withLock { $0 } == [first.info, replacement.info])
}

@Test @MainActor func diagnosticNamesAreCapturedOnceAndDoNotControlReplacement() async throws {
    struct Provider: Resident, Swappable {
        let id: Int
        let label: OSAllocatedUnfairLock<String>
        var name: String { label.withLock { $0 } }
    }
    let starts = OSAllocatedUnfairLock(initialState: [ExecutionInfo]())
    let app = Hajime.start(Root(), instrumentation: .intervals { interval in
        guard interval.scope == .startup, interval.execution.is(Provider.self) else { return nil }
        starts.withLock { $0.append(interval.execution) }
        return { measurement in #expect(measurement.execution == interval.execution) }
    })
    let label = OSAllocatedUnfairLock(initialState: "Bank.Connect")
    let first = app.spawn(Provider(id: 1, label: label))
    label.withLock { $0 = "Bank.Reconnect" }
    try await first.ready()
    let sibling = app.spawn(Provider(id: 2, label: .init(initialState: "Bank.Connect")))
    try await sibling.ready()
    let replacement = app.spawn(Provider(id: 1, label: label))
    try await replacement.ready()

    #expect(first.info.name == "Bank.Connect")
    #expect(sibling.info.name == first.info.name)
    #expect(replacement.info.name == "Bank.Reconnect")
    #expect(app[Provider.self, id: 1] === replacement)
    #expect(app[Provider.self, id: 2] === sibling)
    #expect(first.isTerminal)
    #expect(starts.withLock { $0 } == [first.info, sibling.info, replacement.info])
    await app.stop()
}

private struct Consent: Request {}
private struct Pipeline: Resident {
    var requests: Requests { .handle(Consent.self) { request in request.finish() } }
    @StepBuilder var inputs: Steps<Void> {
        Step("same") { _ in await Task.yield() }
        Step("same") { app in try await app.request(Consent()) }
    }
    var steps: Startup {
        Parallel { inputs }
        Background(waitingUpTo: .seconds(1)) { Step("optional") {}.when { false } }
    }
}

@Test @MainActor func intervalsPairAndIdentifyTheirOwners() async throws {
    let traces = OSAllocatedUnfairLock(initialState: [UUID: Instrumentation.Interval]())
    let measurements = OSAllocatedUnfairLock(initialState: [Instrumentation.Measurement]())
    let app = Hajime.start(
        Root(),
        instrumentation: .intervals { interval in
            let id = UUID()
            traces.withLock { $0[id] = interval }
            return { measurement in
                let start = traces.withLock { $0.removeValue(forKey: id) }
                #expect(start == measurement.interval)
                measurements.withLock { $0.append(measurement) }
            }
        })
    let pipeline = app.spawn(Pipeline())
    try await pipeline.ready()
    let silent = app.spawn(Pipeline(), instrumentation: .disabled)
    try await silent.ready()
    await app.stop()
    #expect(traces.withLock { $0.isEmpty })
    let records = measurements.withLock { $0 }
    #expect(!records.contains { $0.execution == silent.info })
    #expect(pipeline.info.parentID == app.info.id)
    let scopes = records.filter { $0.execution == pipeline.info }.map(\.scope)
    #expect(scopes.count == 6)
    #expect(scopes.filter { $0 == .step(name: "same", priority: .userInitiated) }.count == 2)
    #expect(scopes.contains(.request(name: "Consent")))
    #expect(scopes.contains(.readinessBudget))
    #expect(scopes.contains(.teardown))
}

@Test @MainActor func failureIsFixedBeforeReportingAcrossDeadline() async throws {
    struct Failing: Resident {
        var steps: Startup {
            Background(waitingUpTo: .milliseconds(150)) {
                Step("fail") { throw Problem.offline }
            }
        }
    }
    let app = Hajime.start(
        Failing(),
        instrumentation: .measurements { measurement in
            if case .step = measurement.scope { Thread.sleep(forTimeInterval: 0.25) }
        })
    await #expect(throws: Problem.offline) { try await app.ready(timeout: .seconds(2)) }
    await app.stop()
}

@Test @MainActor func restoredStepDoesNotGenerateIntervals() async throws {
    struct Pending: Ephemeral, Swappable {
        var steps: Steps<Int, Int> {
            Step("prepare") {}
            Awaiting { .handled($0) } then: { answer in Step("answer") { answer } }
        }
    }
    let scopes = OSAllocatedUnfairLock(initialState: [Instrumentation.Scope]())
    let app = Hajime.start(
        Root(),
        instrumentation: .measurements { value in
            if value.execution.is(Pending.self) { scopes.withLock { $0.append(value.scope) } }
        })
    let cold = app.spawn(Pending(), from: .awaiting)
    app.send(1)
    #expect(try await cold.value == 1)
    #expect(scopes.withLock { $0 } == [.step(name: "answer", priority: .userInitiated), .teardown, .execution])
    let warm = app.spawn(Pending())
    try await until { if case .awaiting = warm.state { true } else { false } }
    app.send(2)
    #expect(try await warm.value == 2)
    #expect(scopes.withLock { $0 }.contains(.awaiting))
    await app.stop()
}

@Test @MainActor func replacingFromTimingHookPublishesEachStateOnce() async throws {
    let app = Hajime.start(Root())
    let child = app.spawn(
        Session(),
        instrumentation: .measurements { measurement in
            if measurement.scope == .startup {
                MainActor.assumeIsolated { _ = app.spawn(Session()) }
            }
        })
    let updates = child.stateUpdates
    var states: [String] = []
    for await state in updates {
        switch state {
        case .initializing: states.append("initializing")
        case .ready: states.append("ready")
        case .stopping: states.append("stopping")
        case .cancelled(.replaced): states.append("replaced")
        default: Issue.record("Unexpected state")
        }
    }
    #expect(states == ["initializing", "ready", "stopping", "replaced"])
    await app.stop()
}

@Test @MainActor func callbackMeasurementsOmitKeysAndAnswerTypes() async throws {
    let names = OSAllocatedUnfairLock(initialState: [String]())
    let app = Hajime.start(Root(), instrumentation: .measurements { measurement in
        guard case .request(let name) = measurement.scope else { return }
        names.withLock { $0.append(name) }
    })
    let answer: Int = try await app.perform(key: "private") { $0.finish(with: .success(1)) }
    #expect(answer == 1)
    try await app.perform { $0.finish() }
    try await app.perform(key: "private") { await Task.yield() }
    #expect(names.withLock { $0 } == ["Callback", "Callback", "Operation"])
    await app.stop()
}
