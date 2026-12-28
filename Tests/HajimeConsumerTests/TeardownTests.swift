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

@Suite("Lifecycle teardown", .timeLimit(.minutes(1)))
@MainActor
struct TeardownTests {
    private enum Failure: Error { case cleanup, startup, payment }

    @Test("A successful payment publishes its result only after the application handles cleanup")
    func completion() async throws {
        let app = Hajime.start("app")
        var history: [String] = []
        let entered = Gate(), release = Gate()
        @MainActor func dismiss() async throws { throw Failure.cleanup }
        let payment = app.spawn(.ephemeral("payment")) { _ in
            Step("present") {}
        } events: {
            .on(Int.self) { number in .finish { number } }
        } onStop: { @MainActor outcome in
            #expect(outcome == .finished)
            do { try await dismiss() }
            catch { history.append("caught") }
            entered.open()
            await release.wait()
            history.append("dismissed")
        }
        try await payment.ready()
        let reader = Task { @MainActor in
            let value = try await payment.value
            history.append("read")
            return value
        }
        app.send(42)
        await entered.wait()
        #expect(payment.state == .finishing)
        #expect(history == ["caught"])
        #expect(!payment.finish(with: .success(43)))
        release.open()
        #expect(try await reader.value == 42)
        #expect(history == ["caught", "dismissed", "read"])
        #expect(payment.state == .finished)
        #expect(payment.nonFatalFailures.isEmpty)
        await app.stop()
    }

    @Test("Cleanup receives the original startup or callback error", arguments: [true, false])
    func failure(duringStartup: Bool) async {
        let app = Hajime.start("app")
        var failures: [Failure] = []
        let request = app.spawn(.ephemeral("payment", Int.self)) { _ in
            Step("present") { if duringStartup { throw Failure.startup } }
        } onStop: { @MainActor outcome in
            if case .failed(let failure) = outcome, let error = failure.error as? Failure {
                failures.append(error)
            }
        }
        request.finish(with: .failure(Failure.payment))
        let expected: Failure = duringStartup ? .startup : .payment
        await #expect(throws: expected) { _ = try await request.value }
        #expect(failures == [expected])
        await request.stop()
        #expect(failures.count == 1)
        await app.stop()
    }

    @Test("Explicit stop runs once and rejected children never register cleanup")
    func explicitStop() async {
        let app = Hajime.start("app")
        var outcomes: [Hajime.State] = []
        let consent = app.spawn(.ephemeral("consent"), onStop: { @MainActor outcome in
            outcomes.append(outcome)
        })
        await consent.stop()
        await consent.stop()
        #expect(outcomes == [.cancelled(.explicit)])
        await #expect(throws: CancellationReason.explicit) { try await consent.value }
        await app.stop()
        let rejected = app.spawn(.resident("late"), onStop: { _ in
            Issue.record("Rejected child had no lifetime to clean up")
        })
        await rejected.stop()
        #expect(rejected.state == .cancelled(.scopeEnded))
    }

    @Test("Cleanup can request stop without joining itself and cannot read its own result")
    func selfWait() async throws {
        let app = Hajime.start("app")
        weak var current: Hajime.Ephemeral<Void>?
        let login = app.spawn(.ephemeral("login"), onStop: { @MainActor _ in
            guard let current else { Issue.record("Missing login"); return }
            await current.stop()
            await #expect(throws: Hajime.DependencyCycle.self) { try await current.value }
        })
        current = login
        login.finish()
        try await login.value
        await app.stop()
    }

    @Test("Releasing the root still joins child cleanup before root cleanup")
    func releaseRoot() async {
        let done = Gate()
        var order: [String] = []
        var app: Hajime.Cycle? = Hajime.start("app", onStop: { @MainActor outcome in
            #expect(outcome == .cancelled(.scopeEnded))
            order.append("root")
            done.open()
        })
        let child = app?.spawn(.resident("session"), onStop: { @MainActor _ in order.append("session") })
        app = nil
        await done.wait()
        #expect(order == ["session", "root"])
        #expect(child?.state == .cancelled(.scopeEnded))
    }

    @Test("Children clean up concurrently after their work returns, then the parent cleans up once")
    func hierarchy() async {
        var history: [String] = []
        let a = Gate(), b = Gate(), running = Gate(), release = Gate()
        let app = Hajime.start("app", onStop: { @MainActor outcome in
            #expect(outcome == .cancelled(.explicit))
            #expect(!Task.isCancelled)
            history.append("root")
        })
        let session = app.spawn(.resident("session"), onStop: { @MainActor [weak app] reason in
            #expect(reason == .cancelled(.scopeEnded))
            await app?.stop()
            history.append("session")
        })
        let login = session.spawn(.ephemeral("login"), onStop: { @MainActor outcome in
            #expect(outcome == .cancelled(.scopeEnded))
            #expect(history.contains("returned"))
            a.open()
            await b.wait()
            history.append("login")
        })
        _ = session.spawn(.resident("other"), onStop: { @MainActor _ in
            b.open()
            await a.wait()
            history.append("other")
        })
        login.submit("owned") {
            Step("busy") { @MainActor in
                running.open()
                await release.wait()
                history.append("returned")
            }
        }
        await running.wait()
        let reader = Task { try await login.value }
        reader.cancel()
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        #expect(history.isEmpty && login.isPending)
        let stop = Task { await app.stop() }
        stop.cancel()
        await stop.value
        await app.stop()
        await #expect(throws: CancellationReason.scopeEnded) { try await login.value }
        #expect(history.first == "returned")
        #expect(Set(history.dropFirst().prefix(2)) == ["login", "other"])
        #expect(Array(history.suffix(2)) == ["session", "root"])
    }

    @Test("Reuse keeps the first cleanup and rapid replacements wait for every predecessor")
    func replacement() async throws {
        let app = Hajime.start("app")
        var history: [String] = []
        let release = Gate(), started = Gate()
        let first = app.spawn(.resident("session"), onStop: { @MainActor outcome in
            #expect(outcome == .cancelled(.replaced))
            started.open()
            await release.wait()
            history.append("first")
        })
        let reused = app.spawn(.resident("session"), onStop: { _ in
            Issue.record("Reuse changed cleanup")
        })
        #expect(reused === first)
        _ = app.spawn(.resident("session"), policy: .replace) { _ in
            Step("skipped") { Issue.record("Superseded startup ran") }
        } onStop: { @MainActor _ in
            history.append("middle")
        }
        await started.wait()
        let last = app.spawn(.resident("session"), policy: .replace) { _ in
            Step("last") { @MainActor in history.append("last") }
        }
        #expect(history.isEmpty)
        release.open()
        try await last.ready()
        #expect(history == ["first", "middle", "last"])
        await app.stop()
    }

    @Test("Descendants wait for retiring session cleanup and can still unblock their new parent")
    func descendantStartup() async throws {
        let app = Hajime.start("app")
        let cleaning = Gate(), release = Gate(), configured = Gate()
        var history: [String] = []
        let old = app.spawn(.resident("session"), onStop: { @MainActor _ in
            cleaning.open()
            await release.wait()
            history.append("clear")
        })
        let session = app.spawn(.resident("session"), policy: .replace) { _ in
            Step("wait-for-profile") { await configured.wait() }
        }
        await cleaning.wait()

        let profile = session.spawn(.resident("profile"))
        let sdk = profile.spawn(.resident("sdk"), events: {
            .on(Int.self) { _ in
                history.append("configure")
                configured.open()
                return .handled
            }
        })
        app.send(1)
        #expect(!profile.isReady && !sdk.isReady)
        #expect(history.isEmpty)
        release.open()
        try await session.ready()
        #expect(history == ["clear", "configure"])
        #expect(old.state == .cancelled(.replaced))
        #expect(session.spawn(.resident("empty")).isReady)
        await app.stop()
    }
}
