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

import os
import Testing
@testable import Hajime

@Suite("Scoped plans", .timeLimit(.minutes(1)))
struct ScopePlanTests {
    private enum Problem: Error { case unavailable }

    @Test("Reuse preserves one plan across a cancelled caller and a surviving caller")
    func reuse() async throws {
        let runs = OSAllocatedUnfairLock(initialState: [Instrumentation.Measurement]())
        let scope = Scope(instrumentation: .measurements { measurement in
            if measurement.scope == .plan { runs.withLock { $0.append(measurement) } }
        })
        let started = Resumable<Void>("started")
        let finish = Resumable<Void>("finish")
        let launch = Task {
            try await scope.run("launch", policy: .reuse) {
                Step("restore") {
                    started.resume()
                    try await finish.value
                }
                Step("authorize") { throw Problem.unavailable }
            }
        }
        try await started.value
        launch.cancel()
        await #expect(throws: CancellationReason.reader) { try await launch.value }
        let candidate = Plan("launch") {
            Step("unexpected") { Issue.record("Reused work started again") }
        }
        let survivor = Task { try await scope.run(candidate, policy: .reuse) }
        // The reused caller must have selected the plan before we release it.
        let deadline = TestDeadline("missing survivor")
        while scope.waiterCount(forPlan: "launch") != 1 {
            try deadline.check()
            await Task.yield()
        }
        finish.resume()
        await #expect(throws: Problem.unavailable) { try await survivor.value }
        let results = runs.withLock { $0 }
        #expect(results.map(\.outcome) == [.failed(errorType: "Problem")])
        try await scope.run("launch", policy: .reuse) {}
        await scope.cancel()
    }

    @Test("Unnamed plans match their copies but never another declaration or the default label")
    func unnamedPlanIdentity() async throws {
        let scope = Scope()
        let started = Resumable<Void>("started")
        let finish = Resumable<Void>("finish")
        let plan = Plan {
            Step("hold") {
                started.resume()
                try await finish.value
            }
        }
        let first = Task { try await scope.run(plan, policy: .reuse) }
        try await started.value
        let deadline = TestDeadline("missing unnamed plan")
        while finish.pendingWaiterCount != 1 {
            try deadline.check()
            await Task.yield()
        }
        try await scope.run(Plan {}, policy: .replace)
        try await scope.run("plan", policy: .replace) {}
        #expect(finish.pendingWaiterCount == 1)
        try await scope.run(plan.when { false }, policy: .replace)
        finish.resume()
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await scope.cancel()
    }

    @Test("Concurrent reuse runs one plan for all waiting callers")
    func concurrentReuse() async throws {
        let scope = Scope()
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let release = Resumable<Void>("release")
        let readers = (0..<32).map { _ in
            Task {
                try await scope.run("foreground", policy: .reuse) {
                    Step("synchronize") {
                        starts.withLock { $0 += 1 }
                        try await release.value
                    }
                }
            }
        }
        let deadline = TestDeadline("missing foreground callers")
        while scope.waiterCount(forPlan: "foreground") != readers.count {
            try deadline.check()
            await Task.yield()
        }
        readers[0].cancel()
        await #expect(throws: CancellationReason.reader) { try await readers[0].value }
        release.resume()
        for reader in readers.dropFirst() { try await reader.value }
        #expect(starts.withLock { $0 } == 1)
        await scope.cancel()
    }

    @Test("A plan reporting cancellation is distinct from a reader leaving")
    func stepCancellation() async throws {
        let scope = Scope()
        await #expect(throws: CancellationReason.explicit) {
            try await scope.run("cancel") {
                Step("abort") { throw CancellationError() }
            }
        }
        let request = Resumable<Void>("chain") {
            Step("nested") { throw CancellationReason.replaced }
        }
        await #expect(throws: CancellationReason.replaced) { try await request.value }
        #expect(request.state == .cancelled(.replaced))
        await scope.cancel()
    }

    @Test("Queued replacements join earlier work even when their own readers have left")
    func replacement() async throws {
        let scope = Scope()
        let entered = Resumable<CheckedContinuation<Void, Never>>("entered")
        let returned = Resumable<Void>("returned")
        let first = Task {
            try await scope.run("sync", policy: .reuse) {
                Step("hold") {
                    await withCheckedContinuation { entered.resume(returning: $0) }
                    #expect(Task.isCancelled)
                    returned.resume()
                }
            }
        }
        let release = try await entered.value
        let middle = Task {
            try await scope.run("sync", policy: .replace) {
                Step("unexpected") { Issue.record("Superseded work ran") }
            }
        }
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        let sync = Plan("sync") {
            Step("finish") { #expect(returned.state == .completed) }
        }
        let last = Task { try await scope.run(sync, policy: .replace) }
        await #expect(throws: CancellationReason.replaced) { try await middle.value }
        release.resume()
        try await last.value
        await scope.cancel()
    }

    @Test("Cancelling a scope joins its plans after delivering the reason to all callers")
    func close() async throws {
        let scope = Scope()
        let entered = Resumable<CheckedContinuation<Void, Never>>("entered")
        let returned = Resumable<Void>("returned")
        let reader = Task {
            try await scope.run("sync") {
                Step("hold") {
                    await withCheckedContinuation { entered.resume(returning: $0) }
                    returned.resume()
                }
            }
        }
        let release = try await entered.value
        let closing = Task {
            await scope.cancel()
            #expect(returned.state == .completed)
        }
        await #expect(throws: CancellationReason.scopeEnded) { try await reader.value }
        await #expect(throws: CancellationReason.scopeEnded) {
            try await scope.run("after") {
                Step("unexpected") { Issue.record("Closed scope executed a step") }
            }
        }
        release.resume()
        await closing.value
    }

    @Test("Matching excludes independent work, other scopes and callback operations")
    func isolation() async throws {
        let scope = Scope()
        let other = Scope()
        let callback = scope.begin(Resumable<Void>("work"), policy: .reuse)
        let started = Resumable<Void>("started")
        let release = Resumable<Void>("release")
        let reader = Task {
            try await scope.run("work", policy: .replace) {
                Step("held") {
                    started.resume()
                    try await release.value
                }
            }
        }
        try await started.value
        try await scope.run("work") {}
        try await other.run("work", policy: .replace) {}
        try await scope.run("other", policy: .reuse) {}
        #expect(callback.state == .awaitingResume)
        release.resume()
        try await reader.value
        await scope.cancel()
        await other.cancel()
    }

    @Test("An already cancelled caller cannot replace an operation")
    func cancelledBeforeAdmission() async throws {
        let scope = Scope()
        let started = Resumable<Void>("started")
        let finish = Resumable<Void>("finish")
        let first = Task {
            try await scope.run("sync", policy: .replace) {
                Step("wait") {
                    started.resume()
                    try await finish.value
                }
            }
        }
        try await started.value
        let reader = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await scope.run("sync", policy: .replace) {
                Step("unexpected") { Issue.record("Cancelled caller submitted work") }
            }
        }
        await #expect(throws: CancellationReason.reader) { try await reader.value }
        finish.resume()
        try await first.value
        await scope.cancel()
    }

    @Test("A member may close the scope and cannot await itself through reuse")
    func selfWait() async {
        let scope = Scope()
        await #expect(throws: Hajime.DependencyCycle.self) {
            try await scope.run("open", policy: .reuse) {
                Step("again") { try await scope.run("open", policy: .reuse) {} }
            }
        }
        await #expect(throws: CancellationReason.scopeEnded) {
            try await scope.run("close") {
                Step("end") { await scope.cancel() }
            }
        }
        await scope.cancel()
    }

    @Test("Scope termination stays cancellation in nested plans, progress and timing",
          arguments: [false, true])
    func propagation(background: Bool) async throws {
        let scope = Scope()
        await scope.cancel()
        let measurements = OSAllocatedUnfairLock(initialState: [Instrumentation.Measurement]())
        let plan = Plan {
            Parallel {
                Step("refresh") { try await scope.run("closed") {} }
            }
        }
        await #expect(throws: CancellationReason.scopeEnded) { try await plan.run() }
        let boot = Bootstrap(instrumentation: .measurements { measurement in
            measurements.withLock { $0.append(measurement) }
        }) {
            if background { Background { plan } } else { plan }
        }
        let progress = boot.progress
        boot.start()
        if background {
            try await boot.waitUntilReady()
        } else {
            await #expect(throws: CancellationReason.scopeEnded) { try await boot.waitUntilReady() }
            #expect(boot.state == .cancelled)
            await #expect(throws: CancellationReason.scopeEnded) { try await boot.waitUntilReady() }
        }
        for await event in progress where event.phase.isTerminal {
            guard case .cancelled = event.phase else {
                Issue.record("Expected cancellation")
                break
            }
            #expect(!event.isNonFatalFailure)
            break
        }
        await boot.cancel()
        #expect(boot.nonFatalFailures.isEmpty)
        let results = measurements.withLock { $0 }
        #expect(results.contains { $0.scope == .operation(step: "refresh") && $0.outcome == .cancelled })
        for measurement in results {
            if case .failed = measurement.outcome { Issue.record("Cancellation reported as failure") }
        }
    }
}
