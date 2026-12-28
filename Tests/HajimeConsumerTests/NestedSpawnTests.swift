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

@Suite("Children created inside steps", .timeLimit(.minutes(1)))
@MainActor
struct NestedSpawnTests {
    enum Failure: Error { case unavailable }

    @Test("Startup reports the enclosing step separately from child progress")
    func sequence() async throws {
        var order: [String] = []
        let app = Hajime.start("app") { app in
            Step("restore") { @MainActor in order.append("restore") }
            Step("start-profile") { @MainActor in
                let profile = app.spawn(.resident("profile")) { profile in
                    let _ = order.append("build")
                    Step("load") { @MainActor in order.append("load") }
                    Step("consent") { @MainActor in
                        let consent = profile.spawn(.ephemeral("consent")) { consent in
                            Step("request") { @MainActor in
                                order.append("request")
                                consent.finish { @MainActor in order.append("accepted") }
                            }
                        }
                        try await consent.value
                    }
                } events: {
                    order.append("register")
                    return .on(Int.self) { _ in .handled }
                }
                try await profile.ready()
            }
            Step("navigate") { @MainActor in order.append("navigate") }
        }
        #expect(order.isEmpty)
        #expect(app.stepCount == 3)
        try await app.ready()
        #expect(order == ["restore", "build", "register", "load", "request", "accepted", "navigate"])
        let profile = try await app.ready(.resident("profile"), timeout: .zero)
        #expect(profile.stepCount == 2)
        await app.stop()
        #expect(profile.state == .cancelled(.scopeEnded))
        var names: [String] = []
        for await step in app.progress { names.append(step.name) }
        #expect(names == ["restore", "start-profile", "navigate"])
    }

    @Test("Skipped children never install handlers, even when a callback arrives early")
    func skipped() async throws {
        var received = 0
        let app = Hajime.start("app") { app in
            Step("skipped") { @MainActor in
                let child = app.spawn(.resident("skipped")) { _ in
                    let _ = Issue.record("Built a skipped resident")
                    Step("work") {}
                }
                try await child.ready()
            }.when { false }
            Plan {
                Step("prompt") { @MainActor in
                    let prompt = app.spawn(.ephemeral("prompt"), events: {
                        Issue.record("Registered a skipped prompt")
                        return .on(Int.self) { _ in .finish {} }
                    })
                    try await prompt.value
                }
            }.when { false }
            Step("consent") { @MainActor in
                let consent = app.spawn(.ephemeral("consent")) { _ in
                    Step("request") { @MainActor in app.send(1) }
                } events: {
                    .on(Int.self) { number in .finish { @MainActor in received += number } }
                }
                try await consent.value
            }
        }
        app.send(42)
        try await app.ready()
        #expect(received == 1)
        await app.stop()
        var skipped: [String] = []
        for await step in app.progress {
            if case .skipped = step.phase { skipped.append(step.name) }
        }
        #expect(skipped == ["skipped", "prompt"])
    }

    @Test("Each plan run applies policy again and a stored gate remains the same wait")
    func repeated() async throws {
        let app = Hajime.start("app")
        var starts: [String] = []
        let gate = app.spawn(.ephemeral("once"))
        let plan = Plan {
            gate.wait
            Step("session") { @MainActor in
                let session = app.spawn(.resident("session")) { _ in
                    let _ = starts.append("session")
                    Step("setup") {}
                }
                try await session.ready()
            }
            Step("profile") { @MainActor in
                let profile = app.spawn(.resident("profile"), policy: .replace) { _ in
                    Step("load") { @MainActor in starts.append("profile") }
                }
                try await profile.ready()
            }
            Step("unlock") { @MainActor in
                let unlock = app.spawn(.ephemeral("unlock")) { unlock in
                    let _ = starts.append("unlock")
                    Step("present") { unlock.finish() }
                }
                try await unlock.value
            }
        }
        #expect(starts.isEmpty)
        gate.finish()
        try await plan.run()
        let first = try await app.ready(.resident("profile"))
        try await plan.run()
        #expect(first.state == .cancelled(.replaced))
        #expect(starts == ["session", "profile", "unlock", "profile", "unlock"])
        await app.stop()
    }

    @Test("Parallel waits for both children and a released branch keeps running")
    func parallel() async throws {
        let started = Gate(), presented = Gate(), listening = Gate()
        let load = Gate(), forever = Gate()
        var cleaned = false
        let app = Hajime.start("app") { app in
            Parallel {
                Step("profile") { @MainActor in
                    let profile = app.spawn(.resident("profile")) { _ in
                        Step("load") { started.open(); await load.wait() }
                    }
                    try await profile.ready()
                }
                Step("unlock") { @MainActor in
                    let unlock = app.spawn(.ephemeral("unlock")) { _ in
                        Step("present") { presented.open() }
                    } events: {
                        .on(Int.self) { _ in .finish {} }
                    }
                    try await unlock.value
                }
                Background {
                    Step("listener") { @MainActor in
                        let listener = app.spawn(.resident("listener")) { _ in
                            Step("listen") { @MainActor in
                                listening.open()
                                await forever.wait()
                                cleaned = Task.isCancelled
                            }
                        }
                        try await listener.ready()
                    }
                }
            }
        }
        await started.wait()
        await presented.wait()
        await listening.wait()
        load.open()
        try await app.ready(.resident("profile"))
        #expect(!app.isReady)
        app.send(1)
        try await app.ready()
        #expect(!cleaned)
        await app.stop()
        #expect(cleaned)
    }

    @Test("A shared background budget classifies child failures on either side of release",
          arguments: [true, false])
    func budget(released: Bool) async throws {
        let started = Gate(), fail = Gate()
        let app = Hajime.start("app") { app in
            Background(waitingUpTo: released ? .zero : .seconds(30)) {
                Parallel {
                    Step("configuration") { @MainActor in
                        let configuration = app.spawn(.resident("configuration"))
                        try await configuration.ready()
                    }
                    Step("request") { @MainActor in
                        let request = app.spawn(.ephemeral("request")) { request in
                            Step("fetch") {
                                started.open()
                                await fail.wait()
                                request.finish(with: .failure(Failure.unavailable))
                            }
                        }
                        try await request.value
                    }
                }
            }
        }
        await started.wait()
        if released { try await app.ready() }
        #expect(app.isReady == released)
        fail.open()
        if released {
            for await step in app.progress where step.name == "request" && step.phase.isTerminal {
                #expect(step.isNonFatalFailure)
                break
            }
            #expect(app.isReady)
            #expect(app.nonFatalFailures.count == 1)
        } else {
            await #expect(throws: Failure.unavailable) { try await app.ready() }
            #expect(app.nonFatalFailures.isEmpty)
        }
        await app.stop()
    }

    @Test("An ephemeral joins its own released work before the next step can run")
    func teardown() async throws {
        let listening = Gate(), cancelled = Gate(), release = Gate()
        let cleanup = Task { await release.wait() }
        var advanced = false
        let app = Hajime.start("app") { app in
            Step("authorize") { @MainActor in
                let authorization = app.spawn(.ephemeral("authorize")) { pending in
                    Background {
                        Step("listen") {
                            await withTaskCancellationHandler {
                                listening.open()
                                await cleanup.value
                            } onCancel: { cancelled.open() }
                        }
                    }
                    Step("confirm") {
                        await listening.wait()
                        pending.finish()
                    }
                }
                try await authorization.value
            }
            Step("continue") { @MainActor in advanced = true }
        }
        await cancelled.wait()
        #expect(!advanced && !app.isReady)
        release.open()
        try await app.ready()
        #expect(advanced)
        await app.stop()
    }

    @Test("A handler plan can spawn a child before passing the event to its parent")
    func eventPlan() async throws {
        let received = Gate()
        var order: [String] = []
        let app = Hajime.start("app", events: {
            .on(Int.self) { _ in
                order.append("app")
                received.open()
                return .handled
            }
        })
        let account = app.spawn(.resident("account"))
        _ = account.spawn(.resident("analytics"), events: {
            .on(Int.self) { id in
                .pass {
                    Step("tracking") { @MainActor in
                        let tracking = account.spawn(.resident("tracking")) { _ in
                            Step("start") { @MainActor in order.append("tracking") }
                        }
                        try await tracking.ready()
                    }
                    Step("receipt") { @MainActor in
                        let receipt = account.spawn(.ephemeral("payment", Int.self)) { payment in
                            Step("capture") { payment.finish(with: .success(id)) }
                        }
                        let value = try await receipt.value
                        order.append("receipt \(value)")
                    }
                }
            }
        })
        app.send(42)
        await received.wait()
        #expect(order == ["tracking", "receipt 42", "app"])
        await app.stop()
    }

    @Test("Only a restored user gets a session and navigation waits for its profile",
          arguments: [42, nil] as [Int?])
    func restoreSession(restoredID: Int?) async throws {
        var configured: Int?
        var navigated = false
        let app = Hajime.start("app") { app in
            Step("restore-session") { @MainActor in
                guard let userID = restoredID else { return }
                let session = app.spawn(.resident("session")) { _ in
                    Step("configure") { @MainActor in configured = userID }
                }
                try await session.ready()
            }
            Step("navigate") { @MainActor in
                #expect(configured == restoredID)
                navigated = true
            }
        }
        try await app.ready()
        #expect(navigated)
        if restoredID != nil {
            let session = try await app.ready(.resident("session"), timeout: .zero)
            #expect(session.isReady)
        } else {
            await #expect(throws: Hajime.Timeout.self) {
                try await app.ready(.resident("session"), timeout: .zero)
            }
        }
        await app.stop()
    }

    @Test("Passing named startup and event functions preserves immediate handle inference")
    func namedBuilders() async throws {
        let app = Hajime.start("app")
        var built: [String] = []

        @MainActor @PlanBuilder<Hajime.Startup>
        func setup(_: Hajime.Cycle) -> PlanBuilder<Hajime.Startup> {
            let _ = built.append("setup")
            Step("load") {}
        }
        @MainActor @PlanBuilder<Hajime.Startup>
        func configure(_ session: Hajime.Cycle) -> PlanBuilder<Hajime.Startup> {
            let _ = built.append(session.name)
            Step("profile") { @MainActor in
                let profile = session.spawn(.resident("profile"), setup)
                try await profile.ready()
            }
        }
        @MainActor @PlanBuilder<Hajime.Startup>
        func present(_ prompt: Hajime.Ephemeral<Void>) -> PlanBuilder<Hajime.Startup> {
            let _ = built.append(prompt.name)
            Step("confirm") { prompt.finish() }
        }
        @MainActor func events() -> Hajime.Events<@MainActor () async throws -> Void> {
            built.append("events")
            return .on(Int.self) { _ in .finish {} }
        }

        let session = app.spawn(.resident("session"), configure)
        let prompt = app.spawn(.ephemeral("prompt"), present)
        let gate = app.spawn(.ephemeral("gate"), events: events)
        #expect(built == ["session", "prompt", "events"])
        app.send(1)
        try await session.ready()
        try await prompt.value
        try await gate.value
        #expect(built.last == "setup")
        await app.stop()
    }

    @Test("A void callback registers inside its step and an inferred receipt keeps its value")
    func outputInference() async throws {
        let app = Hajime.start("app")
        var registered = false
        let plan = Plan {
            Step("unlock") { @MainActor in
                let unlock = app.spawn(.ephemeral("unlock", Void.self)) { pending in
                    Step("present") { pending.finish() }
                } events: {
                    registered = true
                    return .on(Bool.self) { _ in .finish {} }
                }
                try await unlock.value
            }
        }
        #expect(!registered)
        try await plan.run()
        #expect(registered)
        let payment = app.spawn(.ephemeral("payment"), events: {
            .on(Int.self) { receipt in .finish { receipt } }
        })
        app.send(42)
        let receipt: Int = try await payment.value
        #expect(receipt == 42)
        await app.stop()
    }

    @Test("A plan waits on the spawned lifetime, even when another resident replaces it")
    func replaced() async throws {
        let app = Hajime.start("app")
        let started = Gate(), hold = Gate()
        let plan = Plan {
            Step("session") { @MainActor in
                let session = app.spawn(.resident("session")) { _ in
                    Step("hold") { started.open(); await hold.wait() }
                }
                try await session.ready()
            }
        }
        let reader = Task { try await plan.run() }
        await started.wait()
        let replacement = app.spawn(.resident("session"), policy: .replace)
        await #expect(throws: CancellationReason.replaced) { try await reader.value }
        try await replacement.ready()
        await app.stop()
    }

    @Test("Cancelling a standalone plan removes only its wait on the shared child")
    func reader() async throws {
        let app = Hajime.start("app")
        let entered = Gate()
        let plan = Plan {
            Step("consent") { @MainActor in
                let consent = app.spawn(.ephemeral("consent"), policy: .reuse) { _ in
                    Step("request") { entered.open() }
                }
                try await consent.value
            }
        }
        let reader = Task { try await plan.run() }
        await entered.wait()
        let consent = app.spawn(.ephemeral("consent"), policy: .reuse)
        let survivor = Task { try await consent.value }
        reader.cancel()
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        #expect(consent.finish())
        try await survivor.value
        await app.stop()
    }
}
