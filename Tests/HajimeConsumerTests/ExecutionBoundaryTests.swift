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

@globalActor private actor ProviderActor {
    static let shared = ProviderActor()
}

@Suite("Execution boundaries", .timeLimit(.minutes(1)))
@MainActor
struct ExecutionBoundaryTests {
    @Test("Synchronous routing stays on the main actor and async work can select another actor")
    func isolation() async throws {
        let closed = OSAllocatedUnfairLock(initialState: [String]())
        let app = Hajime.start("app", onStop: { @ProviderActor _ in
            ProviderActor.preconditionIsolated()
            closed.withLock { $0.append("app") }
        })
        let session = app.spawn(.resident("session")) { _ in
            let _ = MainActor.preconditionIsolated()
            Step("configure") { @ProviderActor in
                ProviderActor.preconditionIsolated()
            }.when { @ProviderActor in
                ProviderActor.preconditionIsolated()
                return true
            }
        } onStop: { @ProviderActor _ in
            ProviderActor.preconditionIsolated()
            closed.withLock { $0.append("session") }
        }
        try await session.ready()
        let payment = session.spawn(.ephemeral("payment")) { _ in
            session.ready
        } events: {
            .on(Int.self) { receipt in
                MainActor.preconditionIsolated()
                return .finish { @ProviderActor in
                    ProviderActor.preconditionIsolated()
                    return receipt
                }
            }
        } onStop: { @ProviderActor outcome in
            ProviderActor.preconditionIsolated()
            #expect(outcome == .finished)
            closed.withLock { $0.append("payment") }
        }
        app.send(42)
        #expect(try await payment.value == 42)
        let direct = session.spawn(.ephemeral("consent", Int.self))
        direct.finish { @ProviderActor in
            ProviderActor.preconditionIsolated()
            return 7
        }
        #expect(try await direct.value == 7)
        await app.stop()
        #expect(closed.withLock { $0 } == ["payment", "session", "app"])
    }

    @Test("The nearest instrumentation applies to all owned work and reuse keeps the original choice")
    func instrumentation() async throws {
        let owners = OSAllocatedUnfairLock(initialState: [String: [String]]())
        func timing(_ label: String) -> Instrumentation {
            .intervals { interval in
                guard case .step(let name, _) = interval.scope else { return nil }
                owners.withLock { $0[label, default: []].append(name) }
                return nil
            }
        }
        let app = Hajime.start("app", instrumentation: timing("root")) { _ in
            Step("root") {}
        }
        try await app.ready()
        let event = Gate()
        let session = app.spawn(.resident("session"), instrumentation: timing("session")) { _ in
            Step("start") {}
        } events: {
            .on(Int.self) { _ in .handled { Step("handle") { event.open() } } }
        }
        try await session.ready()
        app.send(1)
        await event.wait()
        let reused = app.spawn(.resident("session"), instrumentation: .disabled)
        #expect(reused === session)
        try await reused.submit("sync") { Step("submit") {} }.value
        let inherited = session.spawn(.ephemeral("consent")) { _ in Step("inherit") {} }
        inherited.finish()
        try await inherited.value
        let silent = session.spawn(.resident("silent"), instrumentation: .disabled) { _ in
            Step("silent") {}
        }
        try await silent.ready()
        try await silent.submit("muted") { Step("muted") {} }.value
        let child = silent.spawn(.ephemeral("payment"), instrumentation: timing("payment")) { _ in
            Step("custom") {}
        }
        child.finish()
        try await child.value
        let next = app.spawn(.resident("session"), policy: .replace) { _ in Step("fresh") {} }
        try await next.ready()
        try await app.submit("outside") { Step("outside") {} }.value
        await app.stop()
        let recorded = owners.withLock { $0 }
        #expect(recorded["root"] == ["root", "fresh", "outside"])
        #expect(recorded["session"] == ["start", "handle", "submit", "inherit"])
        #expect(recorded["payment"] == ["custom"])
    }
}
