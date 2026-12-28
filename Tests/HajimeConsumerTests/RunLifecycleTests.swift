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
import os
import Testing
import Hajime

private struct FixtureFailure: Error {
    let detail = "never log this"
}

@Suite("Reusable plans", .timeLimit(.minutes(1)))
@MainActor
struct RunLifecycleTests {
    @Test("Plan metadata follows declaration order and preserves duplicate occurrences")
    func introspection() async throws {
        let step = Step("same") {}.when { false }
        let child = Plan {
            step
            Step("nested") {}
        }
        let boot = Hajime.start("app", instrumentation: .intervals { interval in
            #expect(interval.stepNames == ["same", "nested", "same", "last"])
            return { measurement in
                #expect(measurement.stepNames == interval.stepNames)
            }
        }) { _ in
            Parallel {
                child
                step
            }
            Step("last") {}
        }
        try await boot.ready()
    }

    @Test("A step that recovers locally succeeds before the next step starts")
    func localRecovery() async throws {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let owner = Hajime.start("owner")
        let event = owner.spawn(.ephemeral("value", Int.self))
        event.finish(with: .failure(FixtureFailure()))
        let boot = Hajime.start("app") { _ in
            Step("flags") {
                do {
                    _ = try await event.value
                } catch is FixtureFailure {
                    events.withLock { $0.append("fallback") }
                }
            }
            Step("route") { events.withLock { $0.append("route") } }
        }
        try await boot.ready()
        #expect(events.withLock { $0 } == ["fallback", "route"])
        #expect(boot.nonFatalFailures.isEmpty)
        var replay = boot.progress.makeAsyncIterator()
        let progress = try #require(await replay.next())
        guard case .succeeded = progress.phase else {
            Issue.record("Expected success after recovery")
            return
        }
    }

    @Test("Cancellation stops the sequence")
    func cancellation() async {
        let boot = Hajime.start("app") { _ in
            Step("cancel") { throw CancellationError() }
            Step("unexpected") { Issue.record("Continued after cancellation") }
        }
        await #expect(throws: CancellationReason.explicit) { try await boot.ready() }
        #expect(boot.state == .cancelled(.explicit))
        #expect(boot.nonFatalFailures.isEmpty)
    }

    @Test("A conditional plan is evaluated anew each time a resident starts")
    func conditionalPlan() async throws {
        let enabled = OSAllocatedUnfairLock(initialState: false)
        let count = OSAllocatedUnfairLock(initialState: 0)
        let child = Plan {
            Parallel {
                Step("a") { count.withLock { $0 += 1 } }
                Plan { Step("b") { count.withLock { $0 += 1 } } }
            }
        }.when { @MainActor in enabled.withLock { $0 } }
         .when { count.withLock { $0 += 1 }; return true }
        let app = Hajime.start("app")
        let boot = app.spawn(.resident("session")) { _ in child }
        var progress = boot.progress.makeAsyncIterator()
        try await boot.ready()
        for name in ["a", "b"] {
            let item = try #require(await progress.next())
            #expect(item.name == name)
            guard case .skipped = item.phase else { Issue.record("Expected a skip"); return }
        }
        #expect(count.withLock { $0 } == 0)
        enabled.withLock { $0 = true }
        let next = app.spawn(.resident("session"), policy: .replace) { _ in child }
        try await next.ready()
        #expect(count.withLock { $0 } == 3)
    }

    @Test("Concurrent runs of a standalone plan have independent waiters and timing")
    func independentRuns() async throws {
        let owner = Hajime.start("app")
        let event = owner.spawn(.ephemeral("callback"))
        let (started, entered) = AsyncStream.makeStream(of: Void.self)
        let roots = OSAllocatedUnfairLock(initialState: [Instrumentation.Measurement]())
        let timing = Instrumentation.measurements { measurement in
            #expect(measurement.scope != .scheduling)
            if measurement.scope == .plan { roots.withLock { $0.append(measurement) } }
        }
        let plan = Plan { Step("receive") { entered.yield(()); try await event.value } }
        let first = Task { try await plan.run(instrumentation: timing) }
        let second = Task { try await plan.run(instrumentation: timing) }
        for await _ in started.prefix(2) {}
        first.cancel()
        await #expect(throws: CancellationReason.reader) { try await first.value }
        #expect(event.isPending)
        event.finish()
        try await second.value
        let results = roots.withLock { $0 }
        #expect(results.map(\.outcome) == [.cancelled, .succeeded])
        #expect(Set(results.map(\.runID)).count == 2)
        #expect(results.allSatisfy { $0.stepNames == ["receive"] })
    }

    @Test("Overlapping identical intervals return to the exact handler that started them")
    func intervals() async throws {
        let active = OSAllocatedUnfairLock(initialState: Set<UUID>())
        let finished = OSAllocatedUnfairLock(initialState: [Instrumentation.Measurement]())
        let boot = Hajime.start("app", instrumentation: .intervals { interval in
            let id = UUID()
            _ = active.withLock { $0.insert(id) }
            return { measurement in
                #expect(active.withLock { $0.remove(id) } != nil)
                #expect(measurement.scope == interval.scope)
                #expect(measurement.runID == interval.runID)
                #expect(measurement.attempt == interval.attempt)
                #expect(measurement.startOffset == interval.startOffset)
                finished.withLock { $0.append(measurement) }
            }
        }) { _ in
            Parallel {
                for _ in 0..<8 {
                    Background {
                        Step("repeated") {
                            #expect(!active.withLock { $0.isEmpty })
                            throw FixtureFailure()
                        }
                    }
                }
            }
        }
        try await boot.ready()
        for await _ in boot.progress.filter({ $0.isNonFatalFailure }).prefix(8) {}
        await boot.stop()
        #expect(active.withLock { $0.isEmpty })
        #expect(finished.withLock { $0.count } == 27)
        #expect(boot.nonFatalFailures.count == 8)
    }
}
