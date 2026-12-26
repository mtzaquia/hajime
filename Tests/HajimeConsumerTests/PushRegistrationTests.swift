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

// The app owns retry timing and the latest token. Count requests in place
// of calling UIApplication so the test controls every delegate delivery.
@MainActor
private final class PushRegistration {
    private(set) var token: Data?
    private(set) var requests = 0
    private var retryPending = false

    lazy var availability = Resumable<Void>("push-available") {
        Step("register") { @MainActor [weak self] in
            self?.requests += 1
        }
    }

    func registrationFailed() {
        retryPending = true
    }

    func retryIfNeeded() {
        guard retryPending else { return }
        retryPending = false
        requests += 1
    }

    func registered(_ token: Data) {
        self.token = token
        retryPending = false
        availability.resume()
    }
}

@Suite("Push token availability", .timeLimit(.minutes(1)))
@MainActor
struct PushRegistrationTests {
    @Test("A retry releases only the current boot and later boots read the latest token",
          arguments: [false, true])
    func recoverableFailure(restart: Bool) async throws {
        let push = PushRegistration()
        var associated: [Data] = []
        let boot = Bootstrap {
            Background {
                push.availability
                Step("associate-device") { @MainActor in
                    let token = try #require(push.token)
                    associated.append(token)
                }
            }
        }
        #expect(push.requests == 0)
        boot.start()
        try await boot.waitUntilReady()
        while push.availability.state == .idle || push.availability.state == .running {
            try Task.checkCancellation()
            await Task.yield()
        }

        push.registrationFailed()
        #expect(push.requests == 1)
        try #require(push.availability.state == .awaitingResume)
        #expect(associated.isEmpty)

        if restart {
            let progress = boot.progress
            boot.start()
            try await boot.waitUntilReady()
            var cancelled = false
            for await step in progress {
                if step.attempt == 1, case .cancelled = step.phase {
                    #expect(step.name == "push-available")
                    cancelled = true
                }
                if step.attempt == 2, case .continuing = step.phase { break }
            }
            #expect(cancelled)
            try #require(push.availability.state == .awaitingResume)
            #expect(push.requests == 1)
            #expect(associated.isEmpty)
        }

        push.retryIfNeeded()
        #expect(push.requests == 2)
        let first = Data([1])
        push.registered(first)
        await expectAssociation(boot, attempt: restart ? 2 : 1)
        #expect(push.availability.state == .completed)
        #expect(associated == [first])

        let rotated = Data([2])
        push.registered(rotated)
        boot.start()
        try await boot.waitUntilReady()
        await expectAssociation(boot, attempt: restart ? 3 : 2)
        #expect(associated == [first, rotated])
        #expect(push.requests == 2)
        await boot.cancel()
    }

    private func expectAssociation(_ boot: Bootstrap, attempt: UInt64) async {
        for await step in boot.progress where step.phase.isTerminal {
            #expect(step.attempt == attempt)
            guard case .succeeded = step.phase else {
                Issue.record("Unexpected terminal phase for \(step.name)")
                return
            }
            if step.name == "associate-device" { return }
        }
        Issue.record("Missing association")
    }
}
