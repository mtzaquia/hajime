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
import Hajime
import Observation
import Testing

private extension Hajime.Resident {
    static let session = Self("session")
    static let services = Self("services")
}

@Suite("Resident readiness", .timeLimit(.minutes(1)))
@MainActor
struct ReadinessTests {
    enum Failure: Error { case offline }

    @Test("A shutdown observer cannot reuse a child of a closing parent")
    func closingParent() async {
        let app = Hajime.start("app")
        let session = app.spawn(.session)
        _ = withObservationTracking {
            app.state
        } onChange: {
            MainActor.assumeIsolated {
                let rejected = app.spawn(.session)
                #expect(rejected !== session)
                #expect(rejected.state == .cancelled(.scopeEnded))
            }
        }
        await app.stop()
    }

    @Test("A synchronous stop observer sees the replacement and cannot create a second resident")
    func reuseDuringReplacement() async throws {
        let app = Hajime.start("app")
        let first = app.spawn(.session)
        let observed = withObservationTracking {
            first.state
        } onChange: {
            MainActor.assumeIsolated {
                _ = app.spawn(.session) { _ in
                    let _ = Issue.record("Reentrant reuse created a duplicate session")
                    Step("duplicate") {}
                }
            }
        }
        #expect(observed == .ready)
        let next = app.spawn(.session, policy: .replace)
        #expect(try await app.ready(.session) === next)
        await app.stop()
    }

    @Test("A replacement during readiness observation leaves the first handle cancelled")
    func replaceOnReadiness() async throws {
        let app = Hajime.start("app")
        let gate = Gate()
        let first = app.spawn(.session) { _ in Step("load") { await gate.wait() } }
        let ready = withObservationTracking {
            first.isReady
        } onChange: {
            MainActor.assumeIsolated { _ = app.spawn(.session, policy: .replace) }
        }
        #expect(!ready)
        gate.open()
        let latest = try await app.ready(.session, timeout: .seconds(1))
        #expect(latest !== first && latest.isReady)
        #expect(first.state == .cancelled(.replaced))
        #expect(!first.isReady)
        await app.stop()
    }

    @Test("A retry from an observer waits for failed startup cleanup")
    func retryFromObserver() async throws {
        let app = Hajime.start("app")
        let cleanup = Gate(), release = Gate()
        let first = app.spawn(.session) { _ in
            Step("load") { throw Failure.offline }
        } onStop: { _ in
            cleanup.open()
            await release.wait()
        }
        _ = withObservationTracking {
            first.state
        } onChange: {
            MainActor.assumeIsolated { _ = app.spawn(.session) }
        }
        await cleanup.wait()
        await #expect(throws: Hajime.Timeout.self) { _ = try await app.ready(.session, timeout: .zero) }
        release.open()
        let retry = try await app.ready(.session, timeout: .seconds(1))
        #expect(retry !== first)
        await app.stop()
    }

    // Enter the wait on the main actor before the test changes the tree.
    private func reading(
        _ app: Hajime.Cycle, timeout: Duration? = nil
    ) async -> Task<Hajime.Cycle, any Error> {
        let started = Gate()
        let task = Task {
            started.open()
            return try await app.ready(.session, timeout: timeout)
        }
        await started.wait()
        return task
    }

    @Test("Repeated labels keep every startup, event handler and cleanup")
    func independentResidents() async throws {
        let app = Hajime.start("app")
        var started: [Int] = []
        var received: [Int] = []
        var stopped: [Int] = []
        let runs = (0..<6).map { index in
            app.spawn("Run") { child in
                Step("start") { @MainActor in
                    #expect(child.name == "Run")
                    started.append(index)
                }
            } events: {
                .on(Int.self) { _ in
                    received.append(index)
                    return .pass
                }
            } onStop: { @MainActor _ in
                stopped.append(index)
            }
        }
        for run in runs { try await run.ready() }
        #expect(started.sorted() == Array(runs.indices))
        await runs[0].stop()
        #expect(stopped == [0])
        app.send(1)
        #expect(received.sorted() == Array(1..<6))
        await app.stop()
        #expect(stopped.sorted() == Array(runs.indices))
    }

    @Test("Independent children never participate in shared readiness or replacement")
    func sameLabel() async throws {
        let app = Hajime.start("app")
        let waiting = await reading(app)
        let independent = app.spawn("session")
        try await independent.ready()
        await #expect(throws: Hajime.Timeout.self) { _ = try await app.ready(.session, timeout: .zero) }
        await app.spawn("session").stop()
        let failed = app.spawn("session") { _ in Step("load") { throw Failure.offline } }
        await #expect(throws: Failure.offline) { try await failed.ready() }
        let shared = app.spawn(.session)
        #expect(try await waiting.value === shared)
        let replacement = app.spawn(.session, policy: .replace)
        #expect(try await app.ready(.session) === replacement)
        #expect(shared.state == .cancelled(.replaced))
        #expect(independent.isReady)
        await app.stop()
    }

    @Test("Default reuse skips both closures and resolves only direct residents")
    func reuse() async throws {
        let app = Hajime.start("app")
        let waiting = await reading(app)
        let other = app.spawn(.services).spawn(.session)
        let ephemeral = app.spawn(.ephemeral("session"), policy: .reuse)
        let gate = Gate()
        let session = app.spawn(.session) { _ in
            Step("load") { await gate.wait() }
        }
        let reused = app.spawn(.resident("session")) { _ in
            let _ = Issue.record("Rebuilt startup")
            Step("unused") {}
        } events: {
            Issue.record("Rebuilt handlers")
            return nil
        }
        #expect(session === reused && session !== other)
        #expect(!session.isReady)
        await ephemeral.stop()
        gate.open()
        #expect(try await waiting.value === session)
        #expect(try await app.ready(.session) === session)
        #expect(try await app.ready(.session, timeout: .zero) === session)
        try await session.ready(timeout: .zero)
        await app.stop()
    }

    @Test("A named wait follows rapid replacements while a handle stays with its lifetime")
    func replacements() async throws {
        let app = Hajime.start("app")
        let started = Gate()
        let suspended = Gate()
        let first = app.spawn(.session) { _ in
            Step("load") {
                started.open()
                await suspended.wait()
            }
        }
        await started.wait()
        let reader = await reading(app)
        let cancelled = await reading(app)
        cancelled.cancel()
        let second = app.spawn(.session, policy: .replace)
        let last = app.spawn(.session, policy: .replace)
        await #expect(throws: CancellationReason.reader) { _ = try await cancelled.value }
        await #expect(throws: CancellationReason.replaced) { try await first.ready(timeout: .seconds(2)) }
        #expect(second.state == .cancelled(.replaced))
        #expect(try await reader.value === last)
        #expect(last.isReady)
        await app.stop()
    }

    @Test("Cancellation removes only one missing-child wait")
    func cancelReader() async throws {
        let app = Hajime.start("app")
        let waiting = await reading(app)
        let cancelled = await reading(app)
        cancelled.cancel()
        let session = app.spawn(.session)
        await #expect(throws: CancellationReason.reader) { _ = try await cancelled.value }
        #expect(try await waiting.value === session)
        await app.stop()
    }

    @Test("Explicit stop ends existing waits and later callers wait for a fresh child")
    func explicitStop() async throws {
        let app = Hajime.start("app")
        let stopped = await reading(app)
        let gate = Gate()
        let session = app.spawn(.session) { _ in Step("load") { await gate.wait() } }
        await session.stop()
        await #expect(throws: CancellationReason.explicit) { _ = try await stopped.value }
        let next = await reading(app)
        let fresh = app.spawn(.session)
        #expect(try await next.value === fresh)
        await app.stop()
    }

    @Test("Startup failure reaches late readers until a fresh attempt starts",
          arguments: [Hajime.Resident.Policy.reuse, .replace])
    func retry(policy: Hajime.Resident.Policy) async throws {
        final class Problem: Error {}
        let original = Problem()
        let app = Hajime.start("app")
        let waiting = await reading(app)
        let dependency = Plan { app.ready(.session, timeout: .zero) }
        let cleanup = Gate()
        let failed = app.spawn(.session) { _ in
            Step("load") { throw original }
        } onStop: { _ in await cleanup.wait() }
        await #expect { try await waiting.value } throws: { ($0 as? Problem) === original }
        await #expect { try await dependency.run() } throws: { ($0 as? Problem) === original }

        await app.spawn("session").stop()
        await app.spawn(.ephemeral("session"), policy: .replace).stop()
        await #expect { try await app.ready(.session, timeout: .zero) } throws: { ($0 as? Problem) === original }
        // The new attempt supersedes the error even while it is joining the old cleanup.
        let fresh = app.spawn(.session, policy: policy)
        await #expect(throws: Hajime.Timeout.self) { try await dependency.run() }
        cleanup.open()
        #expect(try await app.ready(.session) === fresh)
        try await dependency.run()
        await #expect { try await failed.ready() } throws: { ($0 as? Problem) === original }
        await app.stop()
    }

    @Test("The parent remembers the error without retaining the failed child")
    func failureLifetime() async throws {
        let app = Hajime.start("app")
        weak var previous: Hajime.Cycle?
        do {
            let failed = app.spawn(.session) { _ in Step("load") { throw Failure.offline } }
            previous = failed
            await #expect(throws: Failure.offline) { try await failed.ready() }
            await failed.stop()
        }
        #expect(previous == nil)
        let services = app.spawn(.services)
        await #expect(throws: Hajime.Timeout.self) { _ = try await services.ready(.session, timeout: .zero) }
        await #expect(throws: Failure.offline) { _ = try await app.ready(.session, timeout: .zero) }
        await #expect(throws: Failure.offline) { try await Plan { app.ready(.session, timeout: .zero) }.run() }
        await app.stop()
        await #expect(throws: CancellationReason.scopeEnded) { _ = try await app.ready(.session) }
    }

    @Test("A parent ending fails missing and initializing waits")
    func parentEnds() async {
        let app = Hajime.start("app")
        let missing = await reading(app)
        let owner = app.spawn(.services)
        let gate = Gate()
        _ = owner.spawn(.session) { _ in Step("load") { await gate.wait() } }
        let active = await reading(owner)
        await app.stop()
        for reader in [missing, active] {
            await #expect(throws: CancellationReason.scopeEnded) { _ = try await reader.value }
        }
        await #expect(throws: CancellationReason.scopeEnded) { _ = try await app.ready(.session) }
    }

    @Test("Timeout ends only the wait and covers both absence and initialization")
    func timeouts() async throws {
        let app = Hajime.start("app")
        await #expect(throws: Hajime.Timeout.self) {
            try await app.ready(.session, timeout: .milliseconds(10))
        }
        let surviving = await reading(app)
        let gate = Gate()
        let session = app.spawn(.session) { _ in Step("load") { await gate.wait() } }
        await #expect(throws: Hajime.Timeout.self) { try await session.ready(timeout: .milliseconds(10)) }
        await #expect(throws: Hajime.Timeout.self) {
            _ = try await app.ready(.session, timeout: .zero)
        }
        #expect(session.state == .initializing)
        gate.open()
        #expect(try await surviving.value === session)
        await app.stop()
    }

    @Test("A timed wait survives replacement and expires without stopping the successor")
    func replacementTimeout() async throws {
        let app = Hajime.start("app")
        let missing = await reading(app, timeout: .milliseconds(40))
        let earlier = Gate()
        _ = app.spawn(.session) { _ in Step("prepare") { await earlier.wait() } }
        let surviving = await reading(app)
        let gate = Gate()
        let replacement = app.spawn(.session, policy: .replace) { _ in
            Step("prepare") { await gate.wait() }
        }
        await #expect(throws: Hajime.Timeout.self) { _ = try await missing.value }
        #expect(replacement.state == .initializing)
        gate.open()
        #expect(try await surviving.value === replacement)
        await app.stop()
    }

    @Test("A replacement error from startup is a failure of this attempt")
    func reportedReplacement() async {
        let app = Hajime.start("app")
        let reading = await reading(app)
        _ = app.spawn(.session) { _ in
            Step("dependency") { throw CancellationReason.replaced }
        }
        await #expect(throws: CancellationReason.replaced) { _ = try await reading.value }
        await #expect(throws: Hajime.Timeout.self) { _ = try await app.ready(.session, timeout: .zero) }
        await app.stop()
    }

    @Test("The resident argument selects the child even while its parent is starting")
    func readinessTarget() async throws {
        let gate = Gate()
        let app = Hajime.start("app") { _ in Step("prepare") { await gate.wait() } }
        let session = app.spawn(.session)
        let resolved = try await app.ready(.resident("session"))
        #expect(resolved === session)
        #expect(!app.isReady)
        await #expect(throws: Hajime.Timeout.self) { try await app.ready(timeout: .zero) }

        let specific = Plan { session.ready }
        let named = Plan { app.ready(.session) }
        let replacement = app.spawn(.session, policy: .replace)
        await #expect(throws: CancellationReason.replaced) { try await specific.run() }
        try await named.run()
        #expect(replacement.isReady && !app.isReady)
        gate.open()
        try await app.ready()
        await app.stop()
    }

    @Test("A plan looks up the resident on every run and uses its own deadline")
    func plans() async throws {
        let app = Hajime.start("app")
        let dependency = Plan {
            app.ready(timeout: .seconds(1))
            app.ready(.session, timeout: .zero)
        }
        await #expect(throws: Hajime.Timeout.self) { try await dependency.run() }
        let first = app.spawn(.session)
        try await dependency.run()
        let next = app.spawn(.session, policy: .replace)
        try await next.ready()
        try await dependency.run()
        #expect(first.state == .cancelled(.replaced))
        let services = app.spawn(.services) { _ in
            app.ready(.session)
        }
        try await services.ready()
        #expect(services.stepCount == 1)
        await app.stop()
    }

    @Test("A resident cannot wait for its own startup through its parent")
    func dependencyCycle() async {
        let app = Hajime.start("app")
        let child = app.spawn(.session) { _ in
            app.ready(.session, timeout: .seconds(1))
        }
        await #expect(throws: Hajime.DependencyCycle.self) { try await child.ready() }
        await app.stop()
    }
}
