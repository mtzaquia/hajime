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
import os
import Testing

@Suite("Cycle-owned plans", .timeLimit(.minutes(1)))
@MainActor
struct SubmissionTests {
    @Test("Submissions join replacement cleanup without waiting for the new resident to be ready")
    func replacementBoundary() async throws {
        let app = Hajime.start("app")
        let cleaning = Gate(), release = Gate(), loaded = Gate()
        var history: [String] = []
        _ = app.spawn(.resident("session"), onStop: { @MainActor _ in
            cleaning.open()
            await release.wait()
            history.append("cleaned")
        })
        let session = app.spawn(.resident("session"), policy: .replace) { _ in
            Step("wait-for-load") { await loaded.wait() }
        }
        await cleaning.wait()
        let update = session.submit("load") {
            Step("fetch") { @MainActor in
                history.append("loaded")
                loaded.open()
            }
        }
        try await app.submit("unrelated") { Step("other") {} }.value
        #expect(history.isEmpty)
        release.open()
        try await update.value
        try await session.ready()
        #expect(history == ["cleaned", "loaded"])
        await app.stop()
    }

    @Test("Synchronous submissions select the last request before earlier cleanup completes")
    func replaceInOrder() async throws {
        let session = Hajime.start("session")
        let entered = Gate(), release = Gate()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let cleanup = Task { await release.wait() }
        var order: [String] = []
        let first = session.submit("search", policy: .replace) {
            Step("first") { @MainActor in
                await withTaskCancellationHandler {
                    entered.open()
                    await cleanup.value
                } onCancel: { cancelled.withLock { $0 = true } }
                order.append("cleaned")
            }
        }
        await entered.wait()
        let middle = session.submit("search", policy: .replace) {
            Step("middle") { Issue.record("Superseded request ran") }
        }
        #expect(cancelled.withLock { $0 })
        let last = session.submit(Plan("search") {
            Step("last") { @MainActor in order.append("last") }
        }, policy: .replace)
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await #expect(throws: CancellationReason.replaced) { try await middle.value }
        #expect(order.isEmpty)
        release.open()
        try await last.value
        #expect(order == ["cleaned", "last"])
        await session.stop()
    }

    @Test("A discarded submission runs and reuse shares it across readers")
    func reuse() async throws {
        let session = Hajime.start("session")
        let entered = Gate(), release = Gate()
        var runs = 0
        func refresh() {
            session.submit("refresh", policy: .reuse) {
                Step("fetch") { @MainActor in
                    runs += 1
                    entered.open()
                    await release.wait()
                }
            }
        }
        refresh()
        await entered.wait()
        refresh()
        let shared = session.submit(Plan("refresh") {
            Step("unexpected") { Issue.record("Reused plan restarted") }
        }, policy: .reuse)
        let reader = Task { try await shared.value }
        reader.cancel()
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        release.open()
        try await shared.value
        try await shared.value
        #expect(shared.name == "refresh" && runs == 1)
        await session.stop()
    }

    @Test("Both submit forms return the same storable handle during reuse")
    func storedSubmission() async throws {
        struct Screen: Sendable {
            var refresh: Hajime.Submission?
        }
        var screen = Screen()
        let app = Hajime.start("app")
        let release = Gate()
        let plan = Plan("refresh") { Step("fetch") { await release.wait() } }
        screen.refresh = app.submit(plan, policy: .reuse)
        let update: Hajime.Submission = app.submit("refresh", policy: .reuse) {
            Step("unexpected") { Issue.record("Reused submission ran again") }
        }
        #expect(screen.refresh === update)
        #expect(update.name == "refresh")
        release.open()
        try await update.value
        await app.stop()
        let stored = try #require(screen.refresh)
        try await stored.wait()
        try await stored.value
    }

    @Test("Submissions and void ephemerals compose through ordinary wait steps")
    func compose() async throws {
        func prerequisites(_ update: Step, _ unlock: Step) -> Plan {
            Plan {
                Parallel {
                    update
                    unlock
                }
            }
        }
        let app = Hajime.start("app")
        let gate = app.spawn(.ephemeral("unlock"))
        let release = Gate()
        let refresh = app.submit("refresh") {
            Step("fetch") { await release.wait() }
        }
        let screen = app.spawn("screen", with: prerequisites(refresh.wait, gate.wait))
        #expect(screen.stepCount == 2)
        gate.finish()
        try await gate.value
        #expect(!screen.isReady)
        release.open()
        try await screen.ready()
        await screen.stop()
        var names = Set<String>()
        for await step in screen.progress { names.insert(step.name) }
        #expect(names == ["refresh", "unlock"])
        let kind: Hajime.Ephemeral<Int>.Kind = .ephemeral("receipt")
        let receipt: Hajime.Ephemeral<Int> = app.spawn(kind)
        receipt.finish(with: .success(42))
        #expect(try await receipt.value == 42)
        try await refresh.value
        await app.stop()
    }

    @Test("Reusing a submission cannot make a plan wait on itself")
    func selfWait() async {
        let app = Hajime.start("app")
        let submission = app.submit("sync", policy: .reuse) {
            Step("again") { @MainActor in
                try await app.submit("sync", policy: .reuse) {}.value
            }
        }
        await #expect(throws: Hajime.DependencyCycle.self) { try await submission.value }
        await app.stop()
    }

    @Test("Both wait steps preserve the underlying handle's self-wait check")
    func waitStepCycles() async {
        let app = Hajime.start("app")
        let update = app.submit("update", policy: .reuse) {
            Step("again") { @MainActor in
                try await app.submit("update", policy: .reuse) {}.wait()
            }
        }
        await #expect(throws: Hajime.DependencyCycle.self) { try await update.value }
        let gate = app.spawn(.ephemeral("unlock")) { gate in gate.wait }
        await #expect(throws: Hajime.DependencyCycle.self) { try await gate.value }
        await app.stop()
    }

    @Test("An already cancelled task can submit a plan but cannot wait for its outcome")
    func cancelledSubmitter() async throws {
        let app = Hajime.start("app")
        var runs = 0
        let plan = Plan("refresh") {
            Step("load") { @MainActor in
                try Task.checkCancellation()
                runs += 1
            }
        }
        let update = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let pending = app.submit(plan)
            await #expect(throws: CancellationReason.reader) { try await pending.value }
            return pending
        }.value
        try await update.value
        #expect(runs == 1)
        await app.stop()
    }

    @Test("A cancelled submitter can reuse work and replace it even when discarding the result")
    func cancelledMatching() async throws {
        let app = Hajime.start("app")
        let entered = Gate(), release = Gate()
        var history: [String] = []
        let first = app.submit("search", policy: .reuse) {
            Step("first") { @MainActor in
                entered.open()
                await release.wait()
                history.append("first")
            }
        }
        await entered.wait()
        let (shared, replacement) = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let shared = app.submit("search", policy: .reuse) {
                Step("unexpected") { Issue.record("Reuse started a second search") }
            }
            app.submit("search", policy: .replace) {
                Step("next") { @MainActor in history.append("next") }
            }
            let replacement = app.submit("search", policy: .reuse) {
                Step("unexpected") { Issue.record("Discarded replacement was lost") }
            }
            return (shared, replacement)
        }.value
        release.open()
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await #expect(throws: CancellationReason.replaced) { try await shared.value }
        try await replacement.value
        #expect(history == ["first", "next"])
        await app.stop()
    }

    @Test("Stopped owners reject submissions even from cancelled tasks")
    func rejection() async {
        let app = Hajime.start("app")
        await app.stop()
        let work = Plan("discard") {
            Step("unexpected") { Issue.record("Rejected plan executed") }
        }
        let rejected = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return app.submit(work)
        }.value
        await #expect(throws: CancellationReason.scopeEnded) { try await rejected.value }
        let closed = app.submit(work)
        await #expect(throws: CancellationReason.scopeEnded) { try await closed.value }
    }

    @Test("An unnamed plan matches only copies within its own owner")
    func matching() async throws {
        let app = Hajime.start("app")
        let session = app.spawn(.resident("session"))
        let release = Gate()
        let work = Task { await release.wait() }
        var runs = 0
        let plan = Plan {
            Step("load") { @MainActor in
                runs += 1
                await work.value
            }
        }
        let first = session.submit(plan, policy: .reuse)
        let copy = session.submit(plan.when { true }, policy: .reuse)
        let other = app.submit(plan, policy: .reuse)
        let independent = session.submit(plan)
        try await session.submit(Plan {}, policy: .replace).value
        try await session.submit("plan", policy: .replace) {}.value
        release.open()
        try await first.value
        try await copy.value
        try await other.value
        try await independent.value
        #expect(runs == 3)
        await app.stop()
    }

    @Test("Concurrent reuse shares one execution until it ends")
    func concurrentReuse() async throws {
        let app = Hajime.start("app")
        let release = Gate()
        let (admitted, signals) = AsyncStream.makeStream(of: Void.self)
        var runs = 0
        let plan = Plan("sync") {
            Step("fetch") { @MainActor in
                runs += 1
                await release.wait()
            }
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<32 {
                group.addTask {
                    let handle = await app.submit(plan, policy: .reuse)
                    signals.yield(())
                    try await handle.value
                }
            }
            for await _ in admitted.prefix(32) {}
            release.open()
            try await group.waitForAll()
        }
        #expect(runs == 1)
        try await app.submit(plan, policy: .reuse).value
        #expect(runs == 2)
        await app.stop()
    }

    @Test("A cancelled reader keeps its reason when replacement settles the wait on the same turn")
    func cancellationRace() async throws {
        let app = Hajime.start("app")
        let entered = Gate(), started = Gate(), hold = Gate()
        let original = app.submit("sync", policy: .reuse) {
            Step("pending") { started.open(); await hold.wait() }
        }
        await started.wait()
        let reader = Task {
            entered.open()
            try await original.value
        }
        await entered.wait()
        reader.cancel()
        let successor = app.submit("sync", policy: .replace) {}
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        await #expect(throws: CancellationReason.replaced) { try await original.value }
        try await successor.value
        await app.stop()
    }

    @Test("Stopping an owner settles submissions before joining uncooperative work")
    func closure() async throws {
        let app = Hajime.start("app")
        let entered = Gate(), release = Gate()
        let cleanup = Task { await release.wait() }
        var cleaned = false
        let first = app.submit("slow") {
            Step("work") { @MainActor in
                entered.open()
                await cleanup.value
                cleaned = true
            }
        }
        let second = app.submit("other") { Step("pending") { await Gate().wait() } }
        await entered.wait()
        let closing = Task { await app.stop() }
        await #expect(throws: CancellationReason.scopeEnded) { try await first.value }
        await #expect(throws: CancellationReason.scopeEnded) { try await second.value }
        #expect(!cleaned)
        release.open()
        await closing.value
        #expect(cleaned)
    }
}
