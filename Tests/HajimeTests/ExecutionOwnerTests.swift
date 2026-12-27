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

import Testing
@testable import Hajime

@Suite("Execution ownership")
struct ExecutionOwnerTests {
    @Test("Tasks launched by timing hooks can wait for the observed boot", arguments: [false, true])
    func timingObserver(atStart: Bool) async throws {
        let launched = Resumable<Task<Void, any Error>>("launched")
        let finished = Resumable<Void>("finished")
        let hold = Resumable<Void>("hold")
        let (owners, sender) = AsyncStream.makeStream(of: Bootstrap.self)
        @Sendable func observe() {
            launched.resume(returning: Task {
                defer { finished.resume() }
                let boot = try #require(await owners.first { _ in true })
                try await boot.waitUntilReady()
            })
        }
        let boot = Bootstrap(instrumentation: .intervals { interval in
            guard interval.scope == .operation(step: "observed") else { return nil }
            if atStart { observe() }
            return { _ in if !atStart { observe() } }
        }) {
            Step("observed") {}
            hold
        }
        boot.start()
        let observer = try await launched.value
        let deadline = TestDeadline("missing timing observer")
        while hold.pendingWaiterCount == 0 {
            try deadline.check()
            await Task.yield()
        }
        sender.yield(boot)
        while boot.pendingReadinessCount == 0 && !finished.state.isTerminal {
            try deadline.check()
            await Task.yield()
        }
        hold.resume()
        try await observer.value
        await boot.cancel()
    }

    @Test("An app task can wait after its step ends, including during a replacement",
          arguments: [false, true])
    func waitFromAppTask(restart: Bool) async throws {
        let launched = Resumable<Task<Void, any Error>>("launched")
        let (current, sender) = AsyncStream.makeStream(of: Bootstrap.self)
        let finish = Resumable<Void>("finish")
        let entered = Resumable<Void>("entered")
        let boot = Bootstrap {
            Step("spawn") {
                launched.resume(returning: Task {
                    try await Plan {
                        Step("nested") {
                            entered.resume()
                            let owner = try #require(await current.first { _ in true })
                            try await owner.waitUntilReady()
                        }
                    }.run()
                })
                // The nested plan inherits the guard before the spawning step returns.
                try await entered.value
            }.when { launched.state == .awaitingResume }
            Step("hold") { try await finish.value }
        }

        boot.start()
        let task = try await launched.value
        let deadline = TestDeadline("missing app waiter")
        while finish.pendingWaiterCount == 0 {
            try deadline.check()
            await Task.yield()
        }
        if restart { boot.start() }
        sender.yield(boot)
        while boot.pendingReadinessCount == 0 {
            try deadline.check()
            await Task.yield()
        }
        finish.resume()
        try await task.value
        #expect(boot.isReady)
    }

    @Test("An app task outside the originating closure cancels and joins the current attempt",
          arguments: [false, true], [false, true])
    func cancelFromAppTask(fromCondition: Bool, restart: Bool) async throws {
        let launched = Resumable<Task<Void, any Error>>("launched")
        let (current, sender) = AsyncStream.makeStream(of: Bootstrap.self)
        let restarted = Resumable<Void>("restarted")
        let hold = Resumable<Void>("hold")
        let cleaned = Resumable<Void>("cleaned")

        @Sendable func spawn() {
            launched.resume(returning: Task {
                let owner = try #require(await current.first { _ in true })
                await owner.cancel()
                #expect(cleaned.state == .completed)
            })
        }

        let boot = Bootstrap {
            Step("spawn") { spawn() }.when {
                guard launched.state == .awaitingResume else { return false }
                if fromCondition { spawn() }
                return !fromCondition
            }
            Step("hold") {
                defer { cleaned.resume() }
                try await hold.value
            }.when { !restart || restarted.state == .completed }
        }
        if restart {
            try await boot.startAndWait()
            restarted.resume()
        }
        boot.start()
        let deadline = TestDeadline("missing hold")
        while hold.pendingWaiterCount == 0 {
            try deadline.check()
            await Task.yield()
        }
        sender.yield(boot)
        try await launched.value.value
        #expect(boot.state == .cancelled)
        await boot.cancel()
    }

    @Test("An app task from a completed initial step can read or cancel the operation",
          arguments: [false, true])
    func sharedOperation(cancel: Bool) async throws {
        let launched = Resumable<Task<Void, any Error>>("launched")
        let (current, sender) = AsyncStream.makeStream(of: Resumable<Void>.self)
        let hold = Resumable<Void>("hold")
        let cleaned = Resumable<Void>("cleaned")
        let request = Resumable<Void>("request") {
            Step("spawn") {
                launched.resume(returning: Task {
                    let operation = try #require(await current.first { _ in true })
                    if cancel {
                        await operation.cancel()
                        #expect(cleaned.state == .completed)
                    } else {
                        try await operation.value
                    }
                })
            }
            Step("hold") {
                defer { cleaned.resume() }
                try await hold.value
            }
        }
        let reader = Task { try await request.value }
        let deadline = TestDeadline("missing reader")
        while hold.pendingWaiterCount == 0 {
            try deadline.check()
            await Task.yield()
        }
        sender.yield(request)
        if cancel {
            try await launched.value.value
            await #expect(throws: CancellationReason.explicit) { try await reader.value }
        } else {
            while request.pendingWaiterCount != 2 {
                try deadline.check()
                await Task.yield()
            }
            request.resume()
            hold.resume()
            try await reader.value
            try await launched.value.value
        }
    }

    @Test("Structured child tasks retain the self-wait guard")
    func structuredChild() async throws {
        let (current, sender) = AsyncStream.makeStream(of: Bootstrap.self)
        let boot = Bootstrap {
            Step("check") {
                let owner = try #require(await current.first { _ in true })
                async let ready: Void = owner.waitUntilReady()
                try await ready
            }
        }
        sender.yield(boot)
        await #expect(throws: Hajime.DependencyCycle.self) { try await boot.startAndWait() }
    }
}
