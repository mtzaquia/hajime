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

    @Test("Ephemerals and submitted plans share read-only wait steps and retain distinct owners")
    func compose() async throws {
        func waitFor(_ outcome: some Hajime.Pending<Void>) -> Step { outcome.wait }
        func read<T>(_ outcome: some Hajime.Pending<T>) async throws -> T { try await outcome.value }
        let app = Hajime.start("app")
        let gate = app.spawn(.ephemeral("unlock"))
        let release = Gate()
        let refresh = app.submit("refresh") {
            Step("fetch") { await release.wait() }
        }
        let screen = app.spawn(.resident("screen")) { _ in
            Parallel {
                waitFor(refresh)
                waitFor(gate)
            }
        }
        #expect(screen.stepCount == 2)
        gate.finish()
        try await read(gate)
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
        #expect(try await read(receipt) == 42)
        try await read(refresh)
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

    @Test("Stopped owners and cancelled callers reject work before execution")
    func rejection() async throws {
        let app = Hajime.start("app")
        let work = Plan("discard") {
            Step("unexpected") { Issue.record("Rejected plan executed") }
        }
        let rejected = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return app.submit(work)
        }.value
        await #expect(throws: CancellationReason.reader) { try await rejected.value }
        await app.stop()
        let closed = app.submit(work)
        await #expect(throws: CancellationReason.scopeEnded) { try await closed.value }
    }
}
