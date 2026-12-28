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

import Hajime
import Testing
import os

@Suite("Lifetime ownership", .timeLimit(.minutes(1)))
@MainActor
struct LifetimeTests {
    @Test("An older ephemeral unblocks a newer resident, with no replay to interceptors")
    func authentication() async throws {
        var arrivals: [Int] = []
        var delivered: [Int] = []
        let app = Hajime.start("app")
        let login = app.spawn(.ephemeral("login", Int.self), events: {
            .on(Int.self) { code in
                arrivals.append(code)
                guard code == 42 else { return .pass }
                return .finish { code }
            }
        })
        let session = app.spawn(.resident("session")) { _ in
            Step("authenticate") { _ = try await login.value }
        } events: {
            .on(Int.self) { event in
                delivered.append(event)
                return .handled
            }
        }
        app.send(1)
        app.send(42)
        #expect(arrivals == [1, 42])
        // Keep a regression from hanging the test suite.
        guard arrivals.count == 2 else { await app.stop(); return }
        try await session.ready()
        #expect(delivered == [1])
        #expect(arrivals == [1, 42])
        await app.stop()
    }

    @Test("A duplicate is consumed during capture and unrelated events still propagate")
    func duplicates() async throws {
        let started = Gate()
        let release = Gate()
        var calls = 0
        var fallback: [Int] = []
        let app = Hajime.start("checkout", events: {
            .on(Int.self) { number in
                fallback.append(number)
                return .handled
            }
        })
        let payment = app.spawn(.ephemeral("payment"), events: {
            .on(Int.self) { number in
                if number == 10 {
                    return .finish { @MainActor in
                        calls += 1
                        started.open()
                        await release.wait()
                        return number
                    }
                }
                return .pass
            }
        })
        app.send(10)
        app.send(10)
        await started.wait()
        app.send(10)
        app.send(11)
        #expect(fallback == [11])
        release.open()
        #expect(try await payment.value == 10)
        #expect(calls == 1)
        app.send(10)
        #expect(fallback == [11, 10])
        await app.stop()
    }

    @Test("Releasing the root stops retained descendants including a pending reader")
    func release() async {
        var app: Hajime.Cycle? = Hajime.start("app")
        let session = app!.spawn(.resident("session"))
        let request = session.spawn(.ephemeral("request"), events: { .on(Int.self) { _ in .finish {} } })
        app = nil
        #expect(!session.isReady)
        await #expect(throws: CancellationReason.scopeEnded) { try await request.value }
    }

    @Test("An escaped startup task joins all remaining background cleanup")
    func escapedStop() async throws {
        let start = Gate()
        let entered = Gate()
        let cancel = Gate()
        let release = Gate()
        let returned = Gate()
        let cleanup = Task { await release.wait() }
        var cleaned = false
        let app = Hajime.start("app")
        let child = app.spawn(.resident("child")) { _ in
            Step("schedule") { @MainActor in
                Task { @MainActor in
                    await start.wait()
                    await app.stop()
                    #expect(cleaned)
                    returned.open()
                }
            }
            Background {
                Step("listen") { @MainActor in
                    entered.open()
                    await withTaskCancellationHandler {
                        await cleanup.value
                    } onCancel: { cancel.open() }
                    cleaned = true
                }
            }
        }
        try await child.ready()
        await entered.wait()
        start.open()
        await cancel.wait()
        release.open()
        await returned.wait()
    }

    @Test("Replacing a resident signals cancellation to startup and owned plans before returning")
    func synchronousReplacement() async throws {
        let app = Hajime.start("app")
        let starting = Gate()
        let running = Gate()
        let cancellations = OSAllocatedUnfairLock(initialState: 0)
        func suspended(_ gate: Gate) -> Step {
            Step("pending") {
                let pending = Gate()
                await withTaskCancellationHandler {
                    gate.open()
                    await pending.wait()
                } onCancel: {
                    cancellations.withLock { $0 += 1 }
                }
            }
        }
        let session = app.spawn(.resident("session"), policy: .replace) { _ in suspended(starting) }
        let plan = session.submit("refresh") { suspended(running) }
        await starting.wait()
        await running.wait()
        let next = app.spawn(.resident("session"), policy: .replace)
        #expect(cancellations.withLock { $0 } == 2)
        try await next.ready()
        await #expect(throws: CancellationReason.scopeEnded) { try await plan.value }
        await app.stop()
    }

    @Test("A rapid replacement joins both predecessors and buffers early completion")
    func replacement() async throws {
        let app = Hajime.start("app")
        let started = Gate()
        let cancelled = Gate()
        let unlock = Gate()
        let cleanup = Task { await unlock.wait() }
        var order: [String] = []
        let first = app.spawn(.ephemeral("request"), policy: .replace) { _ in
            Step("start") { @MainActor in
                started.open()
                await withTaskCancellationHandler {
                    await cleanup.value
                } onCancel: { cancelled.open() }
                order.append("cleaned")
            }
        } events: { .on(Int.self) { input in .finish { input } } }
        await started.wait()
        let second = app.spawn(.ephemeral("request"), policy: .replace) { _ in
            Step("unused") { Issue.record("Intermediate child started") }
        } events: { .on(Int.self) { input in .finish { input } } }
        let third = app.spawn(.ephemeral("request"), policy: .replace) { request in
            Step("new") { @MainActor in
                #expect(!request.isPending)
                order.append("new")
            }
        } events: { .on(Int.self) { input in .finish { input } } }
        app.send(42)
        await cancelled.wait()
        #expect(order.isEmpty)
        unlock.open()
        #expect(try await third.value == 42)
        await #expect(throws: CancellationReason.replaced) { _ = try await first.value }
        await #expect(throws: CancellationReason.replaced) { _ = try await second.value }
        #expect(order == ["cleaned", "new"])
        await app.stop()
    }

    @Test("A resident, two output types and a plan share a name without colliding")
    func isolation() async throws {
        let app = Hajime.start("app")
        let resident = app.spawn(.resident("shared"), policy: .reuse)
        let count = app.spawn(.ephemeral("shared"), policy: .reuse, events: { .on(Int.self) { value in .finish { value } } })
        let text = app.spawn(.ephemeral("shared"), policy: .reuse, events: { .on(Int.self) { value in .finish { String(value) } } })
        try await app.submit("shared", policy: .replace) {}.value
        #expect(resident.isReady && count.isReady && text.isReady)
        app.send(2)
        #expect(try await text.value == "2")
        app.send(1)
        #expect(try await count.value == 1)
        await app.stop()
    }

    @Test("Queue warnings do not drop or reorder events and state observation ends")
    func backlog() async throws {
        let release = Gate()
        var received: [Int] = []
        let root = Hajime.start("app") { _ in
            Step("wait") { await release.wait() }
        } events: {
            .on(Int.self) { event in
                received.append(event)
                return .handled
            }
        }
        let updates = root.stateUpdates
        for i in 0..<260 { root.send(i) }
        release.open()
        try await root.ready()
        #expect(received == Array(0..<260))
        await root.stop()
        var states: [Hajime.State] = []
        for await state in updates { states.append(state) }
        #expect(states == [.initializing, .ready, .cancelled(.explicit)])
    }

    @Test("Progress closes after cleanup and replays terminal phases to later subscribers")
    func progressEnds() async throws {
        let started = Gate()
        let pending = Gate()
        let app = Hajime.start("app") { _ in
            Background {
                Step("listen") {
                    started.open()
                    await pending.wait()
                }
            }
        }
        let live = app.progress
        try await app.ready()
        await started.wait()
        await app.stop()
        var phases: [BootProgress.Phase] = []
        for await update in live { phases.append(update.phase) }
        guard case .cancelled = phases.last else { Issue.record("Missing final cancellation"); return }
        var replay: [BootProgress.Phase] = []
        for await update in app.progress { replay.append(update.phase) }
        #expect(replay.count == 1)
        guard case .cancelled = replay.first else { Issue.record("Missing cancellation on replay"); return }
    }

    @Test("Readiness preserves the owner cancellation reason for live and late readers")
    func readinessCancellation() async throws {
        let app = Hajime.start("app")
        let entered = Gate()
        let pending = Gate()
        let first = app.spawn(.resident("session"), policy: .replace) { _ in
            Step("restore") {
                entered.open()
                await pending.wait()
            }
        }
        let reader = Task { try await first.ready() }
        await entered.wait()
        let second = app.spawn(.resident("session"), policy: .replace)
        await #expect(throws: CancellationReason.replaced) { try await reader.value }
        await #expect(throws: CancellationReason.replaced) { try await first.ready() }
        try await second.ready()
        await app.stop()
        await #expect(throws: CancellationReason.scopeEnded) { try await second.ready() }
        await #expect(throws: CancellationReason.explicit) { try await app.ready() }
    }

    @Test("A plan can request its owner's stop without waiting for itself")
    func memberStop() async {
        let app = Hajime.start("app")
        do {
            try await app.submit("logout") { Step("stop") { await app.stop() } }.value
        } catch { #expect(Hajime.isCancellation(error)) }
        await app.stop()
        #expect(app.state == .cancelled(.explicit))
    }
}
