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

@Suite("Push token availability", .timeLimit(.minutes(1)))
@MainActor
struct PushRegistrationTests {
    enum Event: Sendable { case registrationFailed, retryRegistration, tokenAvailable, tokenChanged }

    @Test("Only success releases current and future sessions", arguments: [false, true])
    func recoverableFailure(restart: Bool) async throws {
        var token: Data?
        var associated: [Data] = []
        var requests = 0
        var failures = 0
        let rotated = Gate()
        let retried = Gate()
        let app = Hajime.start("app", events: Event.self)
        let register = Step("register") { @MainActor in
            requests += 1
            if requests == 2 { retried.open() }
        }
        let push = app.spawn(.resident("push"), onEvent: { event in
            switch event {
            case .retryRegistration: return .handled { register }
            case .registrationFailed:
                failures += 1
                return .handled
            default: return .pass
            }
        })
        let available = push.spawn(.ephemeral("push-available")) {
            register
        } onEvent: { event in
            if case .tokenAvailable = event { return .finish {} }
            return .pass
        }
        func didRegister(_ newToken: Data) {
            guard token != newToken else { return }
            let first = token == nil
            token = newToken
            app.send(first ? .tokenAvailable : .tokenChanged)
        }
        func session() -> Hajime.Cycle<Event> {
            let associate = Step("associate-device") { @MainActor in
                associated.append(try #require(token))
                if associated.count == 2 { rotated.open() }
            }
            return app.spawn(.resident("session"), policy: .replace) {
                app.ready
                Background {
                    available
                    associate
                }
            } onEvent: { event in
                guard case .tokenChanged = event else { return .pass }
                return .handled { associate }
            }
        }
        func expectAssociation(_ session: Hajime.Cycle<Event>) async {
            for await step in session.progress where step.name == "associate-device" && step.phase.isTerminal {
                guard case .succeeded = step.phase else { Issue.record("Association failed"); return }
                return
            }
            Issue.record("Missing association")
        }
        var current = session()
        try await current.ready()
        try await available.ready()
        app.send(.registrationFailed)
        #expect(failures == 1 && requests == 1 && !available.state.isTerminal && associated.isEmpty)
        if restart {
            let previous = current
            current = session()
            try await current.ready()
            #expect(previous.state == .cancelled(.replaced))
            #expect(!available.state.isTerminal && associated.isEmpty)
        }
        app.send(.retryRegistration)
        await retried.wait()
        didRegister(Data([1]))
        await expectAssociation(current)
        #expect(associated == [Data([1])])
        didRegister(Data([1]))
        didRegister(Data([2]))
        await rotated.wait()
        #expect(associated == [Data([1]), Data([2])])
        current = session()
        try await current.ready()
        await expectAssociation(current)
        #expect(associated == [Data([1]), Data([2]), Data([2])])
        #expect(requests == 2)
        await app.stop()
    }
}
