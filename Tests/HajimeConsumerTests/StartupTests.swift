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
import Testing

@Suite("Accessing the starting cycle", .timeLimit(.minutes(1)))
@MainActor
struct StartupTests {
    enum Failure: Error { case unavailable }

    @Test("A prebuilt root plan gates events and reports each declared step")
    func rootPlan() async throws {
        let release = Gate()
        var history: [String] = []
        let launch = Plan("launch") {
            Step("load") { @MainActor in
                await release.wait()
                history.append("loaded")
            }
            Step("optional") { Issue.record("Skipped step ran") }.when { false }
        }
        let app = Hajime.start("app", with: launch, events: {
            .on(Int.self) { _ in
                history.append("received")
                return .handled
            }
        }, onStop: { @MainActor _ in history.append("stopped") })
        app.send(1)
        #expect(!app.isReady && app.stepCount == 2 && history.isEmpty)
        release.open()
        try await app.ready()
        await app.stop()
        #expect(history == ["loaded", "received", "stopped"])
        var skipped: [String] = []
        for await step in app.progress {
            if case .skipped = step.phase { skipped.append(step.name) }
        }
        #expect(skipped == ["optional"])
    }

    @Test("The resident declaration selects reuse and replacement even with the same plan")
    func residentPlans() async throws {
        let app = Hajime.start("app")
        let session = Hajime.Resident("session")
        var history: [String] = []
        let restore = Plan("restore") {
            Step("load") { @MainActor in history.append("loaded") }
        }
        let first = app.spawn(session, with: restore, onStop: { @MainActor _ in history.append("cleaned") })
        let unused = Plan { Step("unused") { Issue.record("Reused startup ran") } }
        let reused = app.spawn(session, with: unused, events: {
            Issue.record("Reused handlers were evaluated")
            return nil
        })
        #expect(first === reused)
        try await first.ready()
        let next = app.spawn(session, with: restore, policy: .replace)
        #expect(try await app.ready(session) === next)
        #expect(history == ["loaded", "cleaned", "loaded"])
        let independent = app.spawn("session", with: restore, events: {
            .on(Int.self) { _ in
                history.append("event")
                return .handled
            }
        }, onStop: { @MainActor _ in history.append("independent stopped") })
        try await independent.ready()
        app.send(1)
        await independent.stop()
        #expect(history.suffix(3) == ["loaded", "event", "independent stopped"])
        #expect(next.isReady)
        await app.stop()
    }

    @Test("A prebuilt ephemeral gates early answers and preserves startup failures")
    func ephemeralPlans() async throws {
        let app = Hajime.start("app")
        let release = Gate()
        var history: [String] = []
        let open = Plan {
            Step("open") { @MainActor in
                await release.wait()
                history.append("opened")
            }
        }
        let payment = app.spawn(.ephemeral("payment"), with: open, policy: .reuse, events: {
            .on(Int.self) { id in .finish { id } }
        }, onStop: { @MainActor _ in history.append("cleaned") })
        let reused = app.spawn(.ephemeral("payment", Int.self), with: open, policy: .reuse)
        #expect(reused === payment)
        app.send(42)
        #expect(!payment.isPending && history.isEmpty)
        release.open()
        #expect(try await payment.value == 42)
        #expect(history == ["opened", "cleaned"])

        let fail = Plan { Step("fail") { throw Failure.unavailable } }
        let consent = app.spawn(.ephemeral("consent"), with: fail)
        #expect(consent.finish())
        await #expect(throws: Failure.unavailable) { try await consent.value }
        await app.stop()
    }

    @Test("A root and resident can start children and run owned plans in order")
    func ownership() async throws {
        var order: [String] = []
        let restore = Plan("restore") {
            Step("load") { @MainActor in order.append("restore") }
        }
        let app = Hajime.start("app") { app in
            Step("configure") { @MainActor in order.append("configure") }
            Step("session") { @MainActor in
                let session = app.spawn(.resident("session")) { session in
                    Step("restore-session") { try await session.submit(restore).value }
                    Step("profile") { @MainActor in
                        let profile = session.spawn(.resident("profile")) { _ in
                            Step("configure-sdk") { @MainActor in order.append("profile") }
                        }
                        try await profile.ready()
                    }
                }
                try await session.ready()
                app.send(42)
            }
        } events: {
            .on(Int.self) { value in
                order.append("received \(value)")
                return .handled
            }
        }
        #expect(app.stepCount == 2)
        try await app.ready()
        let session = try await app.ready(.resident("session"), timeout: .zero)
        let profile = try await session.ready(.resident("profile"), timeout: .zero)
        #expect(session.stepCount == 2 && profile.stepCount == 1)
        #expect(order == ["configure", "restore", "profile", "received 42"])
        await session.stop()
        #expect(profile.state == .cancelled(.scopeEnded) && app.isReady)
        await app.stop()
    }

    @Test("A synchronous SDK response is accepted before the initiating step returns")
    func earlyCallback() async throws {
        let app = Hajime.start("app")
        let url = try #require(URL(string: "sample://consent"))
        let request: @Sendable (@Sendable (Result<URL, Failure>) -> Void) -> Void = { callback in
            callback(.success(url))
            callback(.failure(.unavailable))
        }
        let consent = app.spawn(.ephemeral("consent", URL.self)) { consent in
            Step("request") { @MainActor in
                request { result in consent.finish(with: result) }
                #expect(!consent.isPending)
                #expect(consent.state == .finishing && !consent.isReady)
            }
            Step("verify") { @MainActor in
                #expect(!consent.isReady)
            }
        }
        #expect(try await consent.value == url)
        await app.stop()
    }

    @Test("Handlerless Void inference and failure after accepting a callback")
    func voidCallback() async throws {
        let app = Hajime.start("app")
        let unlock = app.spawn(.ephemeral("unlock")) { unlock in
            Step("present") { unlock.finish() }
        }
        try await unlock.value
        let failing = app.spawn(.ephemeral("payment", Int.self)) { payment in
            Step("open") {
                #expect(payment.finish(with: .success(42)))
                throw Failure.unavailable
            }
        }
        await #expect(throws: Failure.unavailable) { _ = try await failing.value }
        await app.stop()
    }

    @Test("Events are installed before startup and compete with direct completion")
    func mixed() async throws {
        let app = Hajime.start("app")
        let payment = app.spawn(.ephemeral("payment")) { payment in
            Step("present") { @MainActor in
                payment.send(7)
                #expect(!payment.isPending)
            }
        } events: {
            .on(Int.self) { id in .finish { id } }
        }
        let receipt: Int = try await payment.value
        #expect(receipt == 7)
        await app.stop()
    }

    @Test("Reuse skips both builders and replacement rejects the old callback")
    func matching() async throws {
        let app = Hajime.start("app")
        var callback: (@Sendable () -> Bool)?
        let old = app.spawn(.ephemeral("consent"), policy: .reuse) { consent in
            Step("present") { @MainActor in callback = { consent.finish() } }
        }
        try await old.ready()
        let reused = app.spawn(.ephemeral("consent", Void.self), policy: .reuse) { _ in
            let _ = Issue.record("Rebuilt startup")
            Step("unused") {}
        } events: {
            Issue.record("Rebuilt handlers")
            return nil
        }
        #expect(reused === old)
        let new = app.spawn(.ephemeral("consent"), policy: .replace) { consent in
            Step("present") { consent.finish() }
        }
        let answer = try #require(callback)
        #expect(!answer())
        await #expect(throws: CancellationReason.replaced) { try await old.value }
        try await new.value
        await app.stop()
    }

    @Test("Startup rejects its own readiness and completion waits")
    func selfWaits() async {
        let app = Hajime.start("app") { app in app.ready }
        await #expect(throws: Hajime.DependencyCycle.self) { try await app.ready() }
        let root = Hajime.start("root")
        let child = root.spawn(.resident("session")) { session in
            Step("loop") { try await session.ready() }
        }
        await #expect(throws: Hajime.DependencyCycle.self) { try await child.ready() }
        let pending = root.spawn(.ephemeral("unlock")) { unlock in
            Step("loop") { try await unlock.value }
        }
        await #expect(throws: Hajime.DependencyCycle.self) { try await pending.value }
        await root.stop()
    }

    @Test("Dropping the returned root cancels captured startup work and its child")
    func release() async throws {
        let entered = Gate()
        let suspended = Gate()
        let cleaned = Gate()
        var child: Hajime.Cycle?
        var app: Hajime.Cycle? = Hajime.start("app") { app in
            Step("listen") { @MainActor in
                child = app.spawn(.resident("session"))
                entered.open()
                await suspended.wait()
                #expect(Task.isCancelled && !app.isReady)
                cleaned.open()
            }
        }
        weak var owner: Hajime.Cycle?
        owner = app
        await entered.wait()
        app = nil
        #expect(owner == nil)
        await cleaned.wait()
        let session = try #require(child)
        #expect(session.state == .cancelled(.scopeEnded))
    }

    @Test("Dropping the root after readiness cancels released work that captures the parameter")
    func releaseAfterReadiness() async throws {
        let entered = Gate()
        let suspended = Gate()
        let cleaned = Gate()
        var app: Hajime.Cycle? = Hajime.start("app") { app in
            Background {
                Step("listen") { @MainActor in
                    entered.open()
                    await suspended.wait()
                    #expect(Task.isCancelled && !app.isReady)
                    cleaned.open()
                }
            }
        }
        try await app?.ready()
        await entered.wait()
        app = nil
        await cleaned.wait()
    }

    @Test("A captured child is released after its startup and teardown return")
    func releaseChild() async throws {
        let app = Hajime.start("app")
        weak var released: Hajime.Cycle?
        do {
            let session = app.spawn(.resident("session")) { session in
                Step("load") { try await session.submit("load") { Step("work") {} }.value }
            }
            released = session
            try await session.ready()
            await session.stop()
        }
        #expect(released == nil)
        await app.stop()
    }
}
