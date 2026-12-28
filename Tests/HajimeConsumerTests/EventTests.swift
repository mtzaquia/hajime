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

@Suite("Typed event routing", .timeLimit(.minutes(1)))
@MainActor
struct EventTests {
    private enum Scene: Sendable { case active, inactive }
    private enum Checkout: Sendable { case approved(Int), rejected }

    @MainActor
    private final class Observer {
        var history: [String] = []

        func sceneChanged(_ event: Scene) -> Hajime.Response<Never> {
            switch event {
            case .active: history.append("active")
            case .inactive: history.append("inactive")
            }
            return .pass
        }

        func open(_ url: URL) -> Hajime.Response<Never> {
            history.append(url.absoluteString)
            return .handled
        }
    }

    @Test("Typed method references compose with inline handlers and reusable registrations")
    func methods() async throws {
        let observer = Observer()
        let base = Hajime.Events<Never>.on(observer.sceneChanged)
        let app = Hajime.start("app", events: {
            base.on(observer.open).on(Int.self) { number in
                observer.history.append(String(number))
                return .handled
            }
        })
        let feature = app.spawn(.resident("feature"), events: { base })
        let url = try #require(URL(string: "sample://account"))
        feature.send(url)
        app.send(Scene.active)
        app.send(url)
        app.send(42)
        app.send("ignored")
        #expect(observer.history == ["active", "active", url.absoluteString, "42"])
        await app.stop()
    }

    @Test("An unrelated, initializing subtree cannot delay or drop a link during replacement")
    func transparentOwners() async throws {
        let observer = Observer()
        let app = Hajime.start("app", events: { .on(observer.open) })
        let gate = Gate()
        let session = app.spawn(.resident("session"), policy: .replace) { _ in
            Step("wait") { await gate.wait() }
        }
        let child = session.spawn(.resident("analytics")) { _ in
            session.ready
        } events: {
            .on(observer.sceneChanged)
        }
        let url = try #require(URL(string: "sample://account"))
        app.send(Scene.active)
        app.send(url)
        #expect(observer.history == [url.absoluteString])
        let replacement = app.spawn(.resident("session"), policy: .replace)
        gate.open()
        try await replacement.ready()
        #expect(child.state == .cancelled(.scopeEnded))
        #expect(observer.history == [url.absoluteString])
        await app.stop()
    }

    @Test("Only matching events wait, and all matching types share a single FIFO")
    func mixedInbox() async throws {
        let gate = Gate()
        let observer = Observer()
        let app = Hajime.start("app", events: {
            .on(Int.self) { number in
                observer.history.append(String(number))
                return .handled
            }
        })
        let session = app.spawn(.resident("session")) { _ in
            Step("wait") { await gate.wait() }
        } events: {
            .on(observer.sceneChanged)
            .on(observer.open)
        }
        let url = try #require(URL(string: "sample://account"))
        app.send(Scene.active)
        app.send(url)
        app.send(7)
        app.send(Scene.inactive)
        #expect(observer.history == ["7"])
        gate.open()
        try await session.ready()
        #expect(observer.history == ["7", "active", url.absoluteString, "inactive"])
        await app.stop()
    }

    @Test("One result is reserved across callback types before startup completes")
    func firstAnswer() async throws {
        let gate = Gate()
        let app = Hajime.start("app")
        var captures = 0
        let payment = app.spawn(.ephemeral("payment")) { _ in
            Step("prepare") { await gate.wait() }
        } events: {
            .on(Checkout.self) { event in
                switch event {
                case .approved(let id):
                    return .finish { @MainActor in
                        captures += 1
                        return id
                    }
                case .rejected: return .finish { throw CancellationError() }
                }
            }
            .on(Int.self) { id in
                .finish { @MainActor in
                    captures += 1
                    return id
                }
            }
        }
        app.send(Checkout.approved(1))
        app.send(2)
        #expect(payment.state == .finishing && captures == 0)
        gate.open()
        #expect(try await payment.value == 1)
        #expect(captures == 1)
        await app.stop()
    }

    @Test("A typed reply method can follow a passing handler on an ephemeral")
    func replyMethod() async throws {
        @MainActor func reply(_ number: Int) -> Hajime.Reply<Int> {
            .finish { number }
        }
        let app = Hajime.start("app")
        let pending = app.spawn(.ephemeral("checkout", Int.self), events: {
            .on(Scene.self) { _ in .pass }
            .on(reply)
        })
        app.send(Scene.active)
        app.send(39)
        #expect(try await pending.value == 39)
        await app.stop()
    }

    @Test("A payload sent through an existential selects only its concrete runtime type")
    func exactType() async {
        @MainActor class Base {}
        final class Specific: Base {}
        var calls: [String] = []
        let app = Hajime.start("app", events: {
            .on(Base.self) { _ in
                calls.append("base")
                return .pass
            }
            .on(Specific.self) { _ in
                calls.append("specific")
                return .pass
            }
        })
        let event: any Sendable = Specific()
        app.send(event)
        #expect(calls == ["specific"])
        await app.stop()
    }

    @Test("Reuse skips registration and replacement installs only the new handlers")
    func reuse() async throws {
        let observer = Observer()
        let app = Hajime.start("app")
        let original = app.spawn(.resident("session"), policy: .reuse, events: { .on(observer.sceneChanged) })
        let reused = app.spawn(.resident("session"), policy: .reuse, events: {
            Issue.record("Rebuilt the handlers of a reused child")
            return .on(observer.open)
        })
        #expect(original === reused)
        app.send(Scene.active)
        let next = app.spawn(.resident("session"), policy: .replace, events: { .on(observer.open) })
        let url = try #require(URL(string: "sample://account"))
        app.send(Scene.inactive)
        app.send(url)
        try await next.ready()
        #expect(observer.history == ["active", url.absoluteString])
        await app.stop()
    }
}
