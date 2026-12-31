import Foundation
import Hajime
import Observation
import Testing

// These callbacks deliberately delay the main actor. Keep them separate
// from consumer tests that need to run work within short request timeouts.
@Suite(.serialized) @MainActor
private struct GroupedDeadlineTests {
    struct Root: Resident {}
    struct Run: Resident {}
    struct Session: Resident {}

    @Test func groupedDeadlineIncludesTheFinalReadinessCheck() async throws {
        let app = Hajime.start(Root())
        try await app.spawn(Session()).ready()
        let run = app.spawn(Run())
        withObservationTracking {
            _ = run.isReady
        } onChange: {
            // The child has woken the reader, but it cannot recheck the group yet.
            Thread.sleep(forTimeInterval: 0.075)
        }
        do {
            _ = try await Hajime.ready(
                app[ready: Session.self], app[ready: Run.self], timeout: .milliseconds(50)
            )
            Issue.record("A late readiness check succeeded")
        } catch is Timeout {}
        #expect(run.isReady)
        await app.stop()
    }

    @Test func groupedWaitObservesShutdownOfEveryParent() async throws {
        let entry = Hajime.start(Root())
        let app = Hajime.start(Root())
        try await app.ready()
        try await app.spawn(Session()).ready()
        withObservationTracking {
            _ = app.state
        } onChange: {
            // Closing the parent already ended the wait before this delay.
            Thread.sleep(forTimeInterval: 0.075)
        }
        let stop = Task { await app.stop() }
        do {
            _ = try await Hajime.ready(
                entry[ready: Run.self], app[ready: Session.self], timeout: .milliseconds(50)
            )
            Issue.record("A group succeeded after a parent closed")
        } catch CancellationReason.parentStopped {}
        await stop.value
        await entry.stop()
    }
}
