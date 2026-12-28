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

@Suite("Direct completion", .timeLimit(.minutes(1)))
@MainActor
struct DirectCompletionTests {
    private enum Failure: Error { case denied, startup }

    @Test("A void child needs neither a result type nor an event")
    func unlock() async throws {
        let app = Hajime.start("app")
        let gate = app.spawn(.ephemeral("unlock"))
        let updates = gate.stateUpdates
        #expect(gate.isPending && gate.isReady)
        #expect(gate.finish())
        #expect(!gate.isPending && !gate.state.isTerminal)
        #expect(gate.state == .finishing)
        #expect(!gate.finish())
        try await Plan { gate.wait }.run()
        #expect(gate.state == .finished)
        #expect(!gate.isPending && !gate.finish())
        var states: [Hajime.State] = []
        for await phase in updates { states.append(phase) }
        #expect(states == [.ready, .finishing, .finished])
        await app.stop()
    }

    @Test("Readiness permits presentation while wait holds the sequence through completion")
    func explicitWait() async throws {
        let app = Hajime.start("app")
        let gate = app.spawn(.ephemeral("unlock"))
        let wait = Plan { gate.wait }
        let session = app.spawn(.resident("session")) { _ in
            gate.ready
            wait
        }
        for await step in session.progress where step.name == "unlock" {
            if case .running = step.phase { break }
        }
        #expect(gate.isReady && gate.isPending && !session.isReady)
        let survivor = Task { try await wait.run() }
        await session.stop()
        #expect(gate.isPending)
        #expect(gate.finish())
        try await survivor.value
        try await wait.run()
        #expect(gate.state == .finished)
        await app.stop()
    }

    @Test("An SDK can answer a specific child from outside the main actor")
    func specificHandle() async throws {
        let app = Hajime.start("app")
        let first = app.spawn(.ephemeral("consent", URL.self))
        let second = app.spawn(.ephemeral("consent", URL.self))
        let url = try #require(URL(string: "sample://consent"))
        let callback: @Sendable (Result<URL, Failure>) -> Void = { result in
            first.finish(with: result)
        }
        await Task.detached { callback(.success(url)) }.value
        #expect(!first.isPending && second.isPending)
        #expect(second.finish(with: .failure(Failure.denied)))
        #expect(try await first.value == url)
        await #expect(throws: Failure.denied) { _ = try await second.value }
        #expect(!second.isPending)
        #expect(!second.finish(with: .success(url)))
        await app.stop()
    }

    @Test("Concurrent callbacks reserve exactly one operation and readers share its result")
    func race() async throws {
        let app = Hajime.start("app")
        let payment = app.spawn(.ephemeral("payment", Int.self))
        actor Provider {
            var captures: [Int] = []
            func capture(_ id: Int) -> Int {
                captures.append(id)
                return id
            }
        }
        let provider = Provider()
        let reader = Task { try await payment.value }
        let winners = await withTaskGroup(of: Int?.self, returning: [Int].self) { group in
            for id in 0..<64 {
                group.addTask {
                    let accepted = payment.finish { await provider.capture(id) }
                    return accepted ? id : nil
                }
            }
            var accepted: [Int] = []
            for await id in group { if let id { accepted.append(id) } }
            return accepted
        }
        #expect(winners.count == 1)
        #expect(try await [reader.value] == winners)
        #expect(try await [payment.value] == winners)
        #expect(await provider.captures == winners)
        await app.stop()
    }

    @Test("The first answer wins across direct and routed callbacks", arguments: [true, false])
    func mixed(directFirst: Bool) async throws {
        let startup = Gate()
        var forwarded: [Int] = []
        let app = Hajime.start("app", events: {
            .on(Int.self) { value in
                forwarded.append(value)
                return .handled
            }
        })
        var captures = 0
        let payment = app.spawn(.ephemeral("payment")) { _ in
            Step("prepare") { await startup.wait() }
        } events: {
            .on(Int.self) { value in
                if value > 0 {
                    return .finish { @MainActor in
                        captures += 1
                        return value
                    }
                }
                return .pass
            }
        }
        #expect(payment.isPending && !payment.isReady)
        if !directFirst { app.send(1) }
        let accepted = payment.finish { @MainActor in
            captures += 1
            return 2
        }
        #expect(accepted == directFirst)
        app.send(3)
        app.send(0)
        #expect(forwarded == [0])
        #expect(payment.state == .finishing && !payment.isPending)
        #expect(captures == 0)
        startup.open()
        #expect(try await payment.value == (directFirst ? 2 : 1))
        #expect(captures == 1)
        await app.stop()
    }

    @Test("Startup failure wins over an early direct finish")
    func startupFailure() async {
        let app = Hajime.start("app")
        let gate = app.spawn(.ephemeral("gate")) { _ in
            Step("prepare") { throw Failure.startup }
        }
        #expect(gate.finish { Issue.record("Completion ran after startup failed") })
        await #expect(throws: Failure.startup) { try await gate.value }
        #expect(!gate.isPending && !gate.finish())
        await app.stop()
    }

    @Test("An accepted completion can still be replaced before it runs")
    func replacement() async throws {
        let app = Hajime.start("app")
        let old = app.spawn(.ephemeral("payment", Int.self), policy: .reuse)
        let same = app.spawn(.ephemeral("payment", Int.self), policy: .reuse)
        #expect(same === old)
        let updates = old.stateUpdates
        #expect(old.finish {
            Issue.record("A replaced completion ran")
            return 1
        })
        let next = app.spawn(.ephemeral("payment", Int.self), policy: .replace)
        #expect(!same.finish(with: .success(2)))
        #expect(next.isPending)
        #expect(next.finish(with: .success(3)))
        await #expect(throws: CancellationReason.replaced) { _ = try await old.value }
        var states: [Hajime.State] = []
        for await phase in updates { states.append(phase) }
        #expect(states == [.ready, .finishing, .cancelled(.replaced)])
        #expect(try await next.value == 3)
        await app.stop()
        let closed = app.spawn(.ephemeral("closed"))
        #expect(!closed.isPending && !closed.finish())
        await #expect(throws: CancellationReason.scopeEnded) { try await closed.value }
    }

    @Test("A cancelled reader leaves the answer available to another reader")
    func readers() async throws {
        let app = Hajime.start("app")
        let consent = app.spawn(.ephemeral("consent", Int.self))
        let first = Task { try await consent.value }
        let second = Task { try await consent.value }
        first.cancel()
        await #expect(throws: CancellationReason.reader) { _ = try await first.value }
        #expect(consent.isPending)
        let result: Result<Int, any Error> = .success(7)
        #expect(consent.finish(with: result))
        #expect(try await second.value == 7)
        #expect(try await consent.value == 7)
        await app.stop()
    }

    @Test("Stopping an owner cancels and joins the running completion")
    func teardown() async {
        let app = Hajime.start("app")
        let payment = app.spawn(.ephemeral("payment", Int.self))
        let started = Gate()
        let suspended = Gate()
        var cleaned = false
        payment.finish { @MainActor in
            started.open()
            await suspended.wait()
            #expect(Task.isCancelled)
            cleaned = true
            return 9
        }
        await started.wait()
        await app.stop()
        #expect(cleaned && !payment.isPending)
        await #expect(throws: CancellationReason.scopeEnded) { _ = try await payment.value }
    }

    @Test("Stopping an unanswered child rejects late callbacks and notifies observers")
    func explicitStop() async {
        let app = Hajime.start("app")
        let gate = app.spawn(.ephemeral("unlock"))
        let changed = Gate()
        let initial = withObservationTracking {
            gate.isPending
        } onChange: {
            changed.open()
        }
        #expect(initial)
        await gate.stop()
        await changed.wait()
        #expect(!gate.isPending && !gate.finish())
        await #expect(throws: CancellationReason.explicit) { try await gate.value }
        await app.stop()
    }

    @Test("Completion failure remains available to later readers")
    func failure() async {
        let app = Hajime.start("app")
        let payment = app.spawn(.ephemeral("payment", Int.self))
        payment.finish { throw Failure.denied }
        await #expect(throws: Failure.denied) { _ = try await payment.value }
        #expect(!payment.finish(with: .success(1)))
        await #expect(throws: Failure.denied) { _ = try await payment.value }
        await app.stop()
    }

    @Test("An operation cannot wait for its own result")
    func selfWait() async {
        let app = Hajime.start("app")
        let pending = app.spawn(.ephemeral("self"))
        pending.finish { try await pending.value }
        await #expect(throws: Hajime.DependencyCycle.self) { try await pending.value }
        await app.stop()
    }

    @Test("A reserved callback can become ready and then stop while the phase stays finishing")
    func observesReadiness() async throws {
        let app = Hajime.start("app")
        let startup = Gate(), capture = Gate(), release = Gate()
        let changed = Gate(), revoked = Gate()
        let payment = app.spawn(.ephemeral("payment")) { _ in
            Step("present") { await startup.wait() }
        }
        payment.finish {
            capture.open()
            await release.wait()
        }
        let before = withObservationTracking { payment.isReady } onChange: { changed.open() }
        #expect(payment.state == .finishing && !before)
        startup.open()
        await capture.wait()
        await changed.wait()
        let during = withObservationTracking { payment.isReady } onChange: { revoked.open() }
        #expect(payment.state == .finishing && during)
        release.open()
        try await payment.value
        await revoked.wait()
        #expect(!payment.isReady)
        await app.stop()
    }
}
