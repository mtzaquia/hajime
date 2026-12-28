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

@Suite("Application scenarios", .timeLimit(.minutes(1)))
@MainActor
struct AppScenarios {
    private enum Event: Sendable {
        case openURL(URL)
        case foreground
        case background
        case unlocked
    }

    // Local fixtures only. A real app delegates validation, correlation and
    // exchanging the callback to the provider for the current request.
    private struct Account: Equatable { let id: Int }
    private struct Receipt: Equatable { let id: Int }

    @Test("Only the current profile configures the SDK before session readiness")
    func profileSetup() async throws {
        enum LoadError: Error { case offline }
        let app = Hajime.start("app", events: Event.self)
        let loading = Gate()
        let release = Gate()
        // This request can return a stale result even after caller cancellation.
        let outstanding = Task { await release.wait(); return Account(id: 1) }
        var configured: [Int] = []
        func signIn(_ load: @escaping @MainActor @Sendable () async throws -> Account) -> Hajime.Cycle<Event> {
            app.spawn(.resident("session"), policy: .replace) {
                app.ready
                Step("configure-sdk") { @MainActor in
                    let profile = try await load()
                    try Task.checkCancellation()
                    configured.append(profile.id)
                }
            }
        }
        let first = signIn {
            loading.open()
            return await outstanding.value
        }
        await loading.wait()
        #expect(!first.isReady && configured.isEmpty)
        let second = signIn { Account(id: 2) }
        release.open()
        try await second.ready()
        #expect(first.state == .cancelled(.replaced))
        #expect(configured == [2])
        let failed = signIn { throw LoadError.offline }
        await #expect(throws: LoadError.offline) { try await failed.ready() }
        #expect(!failed.isReady && configured == [2])
        await app.stop()
    }

    @Test("SSO and an external browser payment claim only their own return links", arguments: [true, false])
    func providerReturns(paymentFirst: Bool) async throws {
        let ssoReturn = try #require(URL(string: "sample://sso/return?state=login-1"))
        let paymentReturn = try #require(URL(string: "sample://pay/return?state=order-2"))
        let checkout = try #require(URL(string: "https://payments.example/checkout/2"))
        let stale = try #require(URL(string: "sample://pay/return?state=old"))
        let ordinary = try #require(URL(string: "sample://account"))
        var routed: [URL] = []
        var browser: [URL] = []
        var signInPresented = false
        var exchanges = 0
        var captures = 0
        let app = Hajime.start("app", events: Event.self, onEvent: { event in
            guard case .openURL(let url) = event else { return .pass }
            // A return link for an expired or already completed request is never navigation.
            if url.host == "pay" || url.host == "sso" { return .handled }
            routed.append(url)
            return .handled
        })
        let session = app.spawn(.resident("session"))
        let login = session.spawn(.ephemeral("sso")) {
            Step("present-sign-in") { @MainActor in signInPresented = true }
        } onEvent: { event in
            if case .openURL(ssoReturn) = event {
                return .finish {
                    exchanges += 1
                    return Account(id: 1)
                }
            }
            return .pass
        }
        let payment = session.spawn(.ephemeral("payment")) {
            Step("open-browser") { @MainActor in browser.append(checkout) }
        } onEvent: { event in
            if case .openURL(paymentReturn) = event {
                return .finish {
                    captures += 1
                    return Receipt(id: 2)
                }
            }
            return .pass
        }
        try await login.ready()
        try await payment.ready()
        #expect(signInPresented && browser == [checkout])
        app.send(.openURL(stale))
        app.send(.openURL(ordinary))
        #expect(login.state == .ready && payment.state == .ready)
        let first = paymentFirst ? paymentReturn : ssoReturn
        app.send(.openURL(first))
        app.send(.openURL(first))
        #expect(paymentFirst ? login.state == .ready : payment.state == .ready)
        app.send(.openURL(paymentFirst ? ssoReturn : paymentReturn))
        #expect(try await login.value == Account(id: 1))
        #expect(try await payment.value == Receipt(id: 2))
        app.send(.openURL(ssoReturn))
        app.send(.openURL(paymentReturn))
        #expect(exchanges == 1 && captures == 1 && routed == [ordinary])
        await app.stop()
    }

    @Test("A resident analytics provider runs before the app handles lifecycle notifications")
    func analytics() async {
        var recorded: [String] = []
        let foreground = Gate()
        let background = Gate()
        let app = Hajime.start("app", events: Event.self, onEvent: { event in
            switch event {
            case .foreground:
                recorded.append("app active")
                foreground.open()
            case .background:
                recorded.append("app inactive")
                background.open()
            default: break
            }
            return .handled
        })
        _ = app.spawn(.resident("analytics"), onEvent: { event in
            switch event {
            case .foreground:
                return .pass { Step("track-active") { @MainActor in recorded.append("track active") } }
            case .background:
                return .pass { Step("flush") { @MainActor in recorded.append("flush") } }
            default:
                return .pass
            }
        })
        app.send(.foreground)
        await foreground.wait()
        app.send(.background)
        await background.wait()
        #expect(recorded == ["track active", "app active", "flush", "app inactive"])
        await app.stop()
    }

    @Test("Startup lock holds navigation, dependent work and ordinary events until unlock")
    func lockedLaunch() async throws {
        let account = try #require(URL(string: "sample://account"))
        let settings = try #require(URL(string: "sample://settings"))
        var timeline: [String] = []
        var unlock: Hajime.Cycle<Event>.Pending<Void>?
        let presented = Gate()
        let app = Hajime.start("app", events: Event.self) {
            Step("unlock") { @MainActor in
                let gate = try #require(unlock)
                presented.open()
                try await gate.value
            }
            Step("prepare-router") { @MainActor in timeline.append("ready") }
        } onEvent: { event in
            switch event {
            case .openURL(let url): timeline.append(url.absoluteString)
            case .foreground: timeline.append("track foreground")
            default: return .pass
            }
            return .handled
        }
        // Install on the same main-actor turn as start, before the first suspension.
        unlock = app.spawn(.ephemeral("lock"), onEvent: { event in
            if case .unlocked = event { return .finish {} }
            return .pass
        })
        let dependent = app.spawn(.resident("session")) { app.ready }
        await presented.wait()
        app.send(.openURL(account))
        app.send(.foreground)
        #expect(!app.isReady && !dependent.isReady && timeline.isEmpty)
        app.send(.unlocked)
        try await dependent.ready()
        #expect(app.isReady)
        #expect(timeline == ["ready", account.absoluteString, "track foreground"])
        app.send(.openURL(settings))
        #expect(timeline.last == settings.absoluteString)
        await app.stop()
    }
}
