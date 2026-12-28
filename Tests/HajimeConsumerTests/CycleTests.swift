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

@Suite("Resident and ephemeral cycles", .timeLimit(.minutes(1)))
@MainActor
struct CycleTests {
    private enum Payments {
        enum Event: Sendable {
            case confirmed(id: Int, code: String)
            case receiptUpdated
        }
    }

    private enum AppEvent: Sendable {
        case openAccount
        case foreground
        case background
        case signedIn(String)
        case payments(Payments.Event)
    }

    @Test("Launch, sign in, pay, handle an ordinary link and sign out")
    func checkout() async throws {
        var history: [String] = []
        let refreshed = Gate()
        let navigated = Gate()

        let app = Hajime.start("application", events: AppEvent.self) {
            Step("configure") { @MainActor in history.append("configured") }
            Background {
                Step("analytics") {}
            }
        } onEvent: { event in
            switch event {
            case .foreground:
                history.append("foreground")
                refreshed.open()
                return .handled
            case .openAccount:
                return .handled {
                    Step("navigate") { @MainActor in
                        history.append("account")
                        navigated.open()
                    }
                }
            default:
                return .pass
            }
        }

        let session = app.spawn(.resident("session")) {
            app.ready
            Step("load-account") { @MainActor in history.append("loaded") }
        } onEvent: { event in
            switch event {
            case .foreground:
                return .pass {
                    Parallel {
                        Step("refresh-account") { @MainActor in history.append("refreshed") }
                        Step("refresh-notifications") {}
                    }
                }
            default:
                return .pass
            }
        }

        try await session.ready()
        let payment = session.spawn(.ephemeral("payment")) {
            session.ready
            Step("open-provider") { @MainActor in history.append("opened") }
        } onEvent: { event in
            switch event {
            case .payments(.confirmed(id: 42, let code)):
                return .finish {
                    history.append("captured")
                    return "receipt-\(code)"
                }
            case .foreground:
                return .pass {
                    Step("check-status") { @MainActor in history.append("checked") }
                }
            default:
                return .pass
            }
        }

        try await payment.ready()
        app.send(.foreground)
        await refreshed.wait()
        app.send(.openAccount)
        await navigated.wait()
        app.send(.payments(.confirmed(id: 42, code: "ok")))
        let receipt = try await payment.value

        #expect(receipt == "receipt-ok")
        #expect(history == ["configured", "loaded", "opened", "checked", "refreshed", "foreground", "account", "captured"])
        #expect(!payment.isReady && session.isReady)
        await session.stop()
        #expect(!session.isReady && app.isReady)
        await app.stop()
    }

    @Test("A pass plan suspends its own event while another event fulfils its dependency")
    func interleavedEvents() async throws {
        var order: [String] = []
        let waiting = Gate()
        let forwarded = Gate()
        let app = Hajime.start("app", events: AppEvent.self, onEvent: { _ in
            order.append("app")
            forwarded.open()
            return .handled
        })
        let login = app.spawn(.ephemeral("login"), onEvent: { event in
            switch event {
            case .signedIn(let account):
                return .finish { account }
            default:
                return .pass
            }
        })
        let session = app.spawn(.resident("session"), onEvent: { event in
            guard case .foreground = event else { return .pass }
            return .pass {
                Step("fetch-credentials") { @MainActor in
                    order.append("waiting")
                    waiting.open()
                    let account = try await login.value
                    order.append(account)
                }
            }
        })

        app.send(.foreground)
        await waiting.wait()
        #expect(order == ["waiting"])
        app.send(.signedIn("authenticated"))
        await forwarded.wait()
        #expect(order == ["waiting", "authenticated", "app"])
        #expect(session.isReady)
        await app.stop()
    }

    @Test("Startup waits for readiness while callbacks are already routable")
    func earlyCallback() async throws {
        let release = Gate()
        var captures: [String] = []
        let app = Hajime.start("app", events: AppEvent.self) {
            Step("configure") { await release.wait() }
        }
        let session = app.spawn(.resident("session")) { app.ready }
        let payment = session.spawn(.ephemeral("payment", String.self)) {
            session.ready
        } onEvent: { event in
            guard case .payments(.confirmed(id: 42, let code)) = event else { return .pass }
            return .finish {
                #expect(session.isReady)
                captures.append(code)
                return code
            }
        }

        app.send(.payments(.confirmed(id: 99, code: "unrelated")))
        app.send(.payments(.confirmed(id: 42, code: "first")))
        app.send(.payments(.confirmed(id: 42, code: "duplicate")))
        #expect(!app.isReady && !session.isReady && captures.isEmpty)
        release.open()
        #expect(try await payment.value == "first")
        #expect(try await payment.value == "first")
        #expect(captures == ["first"])
        await #expect(throws: CancellationReason.scopeEnded) { try await payment.ready() }
        await app.stop()
    }

    @Test("A positive match infers the output, including an asynchronous provider result")
    func inferredOutput() async throws {
        struct Receipt: Equatable { let code: String }
        func capture(_ code: String) async throws -> Receipt { Receipt(code: code) }
        let app = Hajime.start("app", events: AppEvent.self)
        let payment = app.spawn(.ephemeral("payment"), onEvent: { event in
            if case .payments(.confirmed(id: 42, let code)) = event {
                return .finish { try await capture(code) }
            }
            return .pass
        })
        app.send(.payments(.confirmed(id: 42, code: "approved")))
        let receipt: Receipt = try await payment.value
        #expect(receipt.code == "approved")
        await app.stop()
    }

    @Test("Cold links wait in arrival order and warm links use the same handler")
    func coldAndWarmLinks() async throws {
        let release = Gate()
        var opened: [URL] = []
        let app = Hajime.start("application", events: URL.self) {
            Step("configure-navigation") { await release.wait() }
        } onEvent: { url in
            opened.append(url)
            return .handled
        }
        let account = try #require(URL(string: "example://account"))
        let settings = try #require(URL(string: "example://settings"))
        app.send(account)
        app.send(settings)
        #expect(opened.isEmpty)
        release.open()
        try await app.ready()
        #expect(opened == [account, settings])
        app.send(account)
        #expect(opened == [account, settings, account])
        await app.stop()
    }

    @Test("A callback can unblock startup while an ordinary event waits at each resident")
    func queuedRoute() async throws {
        let releaseApp = Gate()
        let releaseSession = Gate()
        let received = Gate()
        var deliveries: [String] = []
        let app = Hajime.start("app", events: AppEvent.self) {
            Step("configure") { await releaseApp.wait() }
        } onEvent: { _ in
            deliveries.append("app")
            return .handled
        }
        let session = app.spawn(.resident("session")) {
            Step("authenticate") { await releaseSession.wait() }
        } onEvent: { _ in
            deliveries.append("session")
            received.open()
            return .pass
        }
        let login = session.spawn(.ephemeral("login"), onEvent: { event in
            if case .signedIn(let user) = event {
                return .finish {
                    releaseSession.open()
                    return user
                }
            }
            deliveries.append("login")
            return .pass
        })

        app.send(.openAccount)
        #expect(deliveries == ["login"])
        app.send(.signedIn("alice"))
        #expect(try await login.value == "alice")
        // No explicit readiness wait drives this delivery.
        await received.wait()
        #expect(deliveries == ["login", "session"])
        _ = session.spawn(.resident("new-feature"), onEvent: { _ in
            Issue.record("A later child received an older event")
            return .handled
        })
        releaseApp.open()
        try await app.ready()
        #expect(deliveries == ["login", "session", "app"])
        await app.stop()
    }

    @Test("Events sent while draining join the tail and a suspended plan delays only its own route")
    func reentrantDelivery() async throws {
        let release = Gate()
        let finishPlan = Gate()
        let forwarded = Gate()
        var sessionOrder: [Int] = []
        var appOrder: [Int] = []
        let app = Hajime.start("app", events: Int.self, onEvent: { number in
            appOrder.append(number)
            if number == 1 { forwarded.open() }
            return .handled
        })
        let session = app.spawn(.resident("session")) {
            Step("start") { await release.wait() }
        } onEvent: { number in
            sessionOrder.append(number)
            if number == 1 {
                app.send(3)
                return .pass {
                    Step("refresh") { await finishPlan.wait() }
                }
            }
            return .pass
        }
        app.send(1)
        app.send(2)
        release.open()
        try await session.ready()
        #expect(sessionOrder == [1, 2, 3])
        #expect(appOrder == [2, 3])
        finishPlan.open()
        await forwarded.wait()
        #expect(appOrder == [2, 3, 1])
        await app.stop()
    }

    @Test("A failed or stopped resident discards pending routes, including their parent delivery")
    func discardPending() async {
        let fail = Gate()
        let pending = Gate()
        var deliveries: [Int] = []
        let app = Hajime.start("app", events: Int.self, onEvent: { number in
            deliveries.append(number)
            return .handled
        })
        let failed = app.spawn(.resident("failed")) {
            Step("load") {
                await fail.wait()
                throw Failure.offline
            }
        } onEvent: { _ in
            Issue.record("Delivered after startup failure")
            return .pass
        }
        app.send(1)
        fail.open()
        await #expect(throws: Failure.offline) { try await failed.ready() }
        await failed.stop()
        let stopped = app.spawn(.resident("stopped")) {
            Step("load") { await pending.wait() }
        } onEvent: { _ in
            Issue.record("Delivered to a stopped resident")
            return .pass
        }
        app.send(2)
        await stopped.stop()
        app.send(3)
        #expect(deliveries == [3])
        await app.stop()
    }

    @Test("A link-only app captures a cold callback and awaits navigation readiness")
    func links() async throws {
        let gate = Gate()
        var ordinary: [URL] = []
        let app = Hajime.start("app", events: URL.self) {
            Step("prepare-router") { await gate.wait() }
        } onEvent: { url in
            ordinary.append(url)
            return .handled
        }
        let login = app.spawn(.ephemeral("login"), onEvent: { url in
            if url.host == "callback" {
                return .finish {
                    try await app.ready()
                    return url
                }
            }
            return .pass
        })
        let callback = try #require(URL(string: "example://callback"))
        let account = try #require(URL(string: "example://account"))
        app.send(callback)
        #expect(!app.isReady && ordinary.isEmpty)
        gate.open()
        #expect(try await login.value == callback)
        app.send(account)
        #expect(ordinary == [account])
        await app.stop()
    }

    private enum Failure: Error { case offline }

    @Test("A callback from inside startup cannot override a startup failure")
    func failedStart() async {
        let app = Hajime.start("app", events: AppEvent.self)
        var received = false
        let login = app.spawn(.ephemeral("login")) {
            Step("open") { @MainActor in
                app.send(.signedIn("early"))
                throw Failure.offline
            }
        } onEvent: { _ in
            received = true
            return .finish { Issue.record("Captured after startup failed") }
        }
        await #expect(throws: Failure.offline) { _ = try await login.value }
        await #expect(throws: Failure.offline) { try await login.ready() }
        #expect(received && app.isReady)
        await app.stop()
    }

    @Test("Readiness failures settle pending values without waiting for an event")
    func startupFailure() async {
        let app = Hajime.start("app", events: AppEvent.self)
        let fail = Plan { Step("load") { throw Failure.offline } }
        let session = app.spawn(.resident("session")) { fail }
        let payment = app.spawn(.ephemeral("payment")) { fail } onEvent: { _ in .finish { 42 } }
        await #expect(throws: Failure.offline) { try await session.ready() }
        await #expect(throws: Failure.offline) { _ = try await payment.value }
        #expect(app.isReady)
        await app.stop()
    }

    @Test("Visit newest subtrees first and skip children removed while passing")
    func snapshot() async throws {
        let suspended = Gate()
        let release = Gate()
        let done = Gate()
        var order: [String] = []
        let app = Hajime.start("app", events: AppEvent.self, onEvent: { _ in
            order.append("app")
            done.open()
            return .handled
        })
        let oldest = app.spawn(.resident("oldest"), onEvent: { _ in
            order.append("oldest")
            return .pass
        })
        let removed = app.spawn(.resident("removed"), onEvent: { _ in
            Issue.record("A stopped child received the event")
            return .handled
        })
        let payment = app.spawn(.ephemeral("payment"), onEvent: { event in
            if case .payments(.receiptUpdated) = event { return .finish { 42 } }
            order.append("payment")
            return .pass
        })
        let login = payment.spawn(.resident("login"), onEvent: { event in
            guard case .foreground = event else { return .pass }
            order.append("login")
            return .pass {
                Step("refresh") {
                    suspended.open()
                    await release.wait()
                }
            }
        })
        _ = app.spawn(.resident("newest"), onEvent: { _ in
            order.append("newest")
            return .pass
        })

        app.send(.foreground)
        await suspended.wait()
        #expect(order == ["newest", "login"])
        await removed.stop()
        _ = oldest.spawn(.resident("late"), onEvent: { _ in
            Issue.record("A new child received an earlier event")
            return .handled
        })
        release.open()
        await done.wait()
        #expect(order == ["newest", "login", "payment", "oldest", "app"])
        app.send(.payments(.receiptUpdated))
        #expect(try await payment.value == 42)
        #expect(!login.isReady)
        await app.stop()
    }

    @Test("A failed pass still propagates and a failed handled plan stays consumed")
    func failedPlans() async {
        let delivery = Gate()
        var events: [String] = []
        let app = Hajime.start("app", events: AppEvent.self, onEvent: { event in
            if case .foreground = event { events.append("foreground") }
            else { Issue.record("Consumed event reached the root") }
            delivery.open()
            return .handled
        })
        let consumed = Gate()
        let fail = Plan { Step("offline") { throw Failure.offline } }
        let session = app.spawn(.resident("session"), onEvent: { event in
            switch event {
            case .background: return .handled { Step("consume") { consumed.open() }; fail }
            default: return .pass { fail }
            }
        })
        app.send(.background)
        app.send(.foreground)
        await delivery.wait()
        await consumed.wait()
        #expect(events == ["foreground"])
        #expect(session.isReady)
        await app.stop()
    }

    @Test("Cancelling one reader leaves the payment and its other reader alive")
    func readers() async throws {
        let app = Hajime.start("app", events: AppEvent.self)
        let payment = app.spawn(.ephemeral("payment"), onEvent: { _ in .finish { 42 } })
        let started = Gate()
        let reader = Task {
            started.open()
            return try await payment.value
        }
        let survivor = Task { try await payment.value }
        await started.wait()
        reader.cancel()
        await #expect(throws: CancellationReason.reader) { _ = try await reader.value }
        app.send(.payments(.receiptUpdated))
        #expect(try await survivor.value == 42)
        #expect(try await payment.value == 42)
        await app.stop()
    }

    @Test("Sign-out detaches descendants immediately and joins suspended event work")
    func signOut() async {
        var cleaned = false
        var deliveries = 0
        let entered = Gate()
        let pending = Gate()
        let cleaning = Gate()
        let release = Gate()
        let cleanup = Task { await release.wait() }
        let app = Hajime.start("app", events: AppEvent.self, onEvent: { _ in
            deliveries += 1
            return .handled
        })
        let session = app.spawn(.resident("session"))
        let payment = session.spawn(.ephemeral("payment"), onEvent: { _ in .finish { 42 } })
        let login = payment.spawn(.ephemeral("login"), onEvent: { event in
            switch event {
            case .signedIn(let account): return .finish { account }
            default:
                return .pass {
                    Step("pending") { @MainActor in
                        defer { cleaned = true }
                        entered.open()
                        await pending.wait()
                        cleaning.open()
                        await cleanup.value
                    }
                }
            }
        })

        app.send(.foreground)
        await entered.wait()
        let stop = Task { await session.stop() }
        await cleaning.wait()
        #expect(!cleaned && !session.isReady && !login.isReady)
        app.send(.signedIn("late"))
        #expect(deliveries == 1)
        release.open()
        await stop.value
        #expect(cleaned && deliveries == 1)
        await #expect(throws: CancellationReason.scopeEnded) { _ = try await payment.value }
        await #expect(throws: CancellationReason.scopeEnded) { _ = try await login.value }
        let rejected = session.spawn(.ephemeral("late"), onEvent: { _ in .finish { 1 } })
        await #expect(throws: CancellationReason.scopeEnded) { _ = try await rejected.value }
        #expect(app.isReady)
        await app.stop()
    }

    @Test("A payment publishes its outcome only after cancelling and joining nested work")
    func nestedTeardown() async throws {
        let started = Gate()
        let pending = Gate()
        var cleaned = false
        let app = Hajime.start("app", events: AppEvent.self)
        let payment = app.spawn(.ephemeral("payment"), onEvent: { _ in .finish { 42 } })
        let provider = payment.spawn(.resident("provider")) {
            Background {
                Step("listen") { @MainActor in
                    defer { cleaned = true }
                    started.open()
                    await pending.wait()
                }
            }
        }
        await started.wait()
        app.send(.payments(.receiptUpdated))
        #expect(try await payment.value == 42)
        #expect(cleaned && !provider.isReady && app.isReady)
        await app.stop()
    }

    @Test("A finishing child can request sign-out without joining itself")
    func signOutFromChild() async {
        let app = Hajime.start("app", events: AppEvent.self)
        let session = app.spawn(.resident("session"))
        let invalidation = session.spawn(.ephemeral("invalidate"), onEvent: { _ in
            .finish { await session.stop() }
        })
        app.send(.background)
        await #expect(throws: CancellationReason.scopeEnded) { try await invalidation.value }
        await session.stop()
        #expect(!session.isReady && app.isReady)
        await app.stop()
    }

    @Test("Explicit stop during completion wins over an uncooperative return value")
    func interruptCompletion() async {
        let started = Gate()
        let pending = Gate()
        let app = Hajime.start("app", events: AppEvent.self)
        let payment = app.spawn(.ephemeral("payment"), onEvent: { _ in
            .finish {
                started.open()
                await pending.wait()
                return 42
            }
        })
        app.send(.payments(.receiptUpdated))
        await started.wait()
        await payment.stop()
        await #expect(throws: CancellationReason.explicit) { _ = try await payment.value }
        await app.stop()
    }
}

// A single consumer may wait before or after the producer opens the gate.
struct Gate: Sendable {
    private let pair = AsyncStream.makeStream(of: Void.self)
    func open() { pair.continuation.finish() }
    func wait() async { for await _ in pair.stream {} }
}
