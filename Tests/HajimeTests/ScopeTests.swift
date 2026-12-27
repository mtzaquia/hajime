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

import Observation
import os
import Testing
@testable import Hajime

private enum CallbackError: Error { case rejected }

@Suite("Scoped resumables", .timeLimit(.minutes(1)))
struct ScopeTests {
    @Test("The outcome is terminal only after completion, failure or cancellation")
    func terminalStates() {
        typealias State = Resumable<Void>.State
        for state in [State.idle, .running, .awaitingResume, .resuming] {
            #expect(!state.isTerminal)
        }
        for state in [State.completed, .failed(Hajime.Failure(CallbackError.rejected)), .cancelled(.explicit)] {
            #expect(state.isTerminal)
        }
    }

    @Test("Typed and erased results share buffering, duplicate and initial failure rules")
    func results() async throws {
        let early = Resumable<Int>("early") { Step("initial") {} }
        let erased: Result<Int, any Error> = .success(1)
        early.resume(with: erased)
        early.resume(with: .failure(CallbackError.rejected))
        #expect(early.state == .idle)
        #expect(try await early.value == 1)

        let failing = Resumable<Int>("initial-error") {
            Step("initial") { throw CallbackError.rejected }
        }
        failing.resume(with: Result<Int, Never>.success(2))
        await #expect(throws: CallbackError.self) { try await failing.value }
        let cancelled = Resumable<Int>("cancelled")
        cancelled.resume(with: .failure(CancellationError()))
        #expect(cancelled.state == .cancelled(.explicit))
    }

    @Test("Only matching names and input types participate in replacement and reuse")
    func matching() async throws {
        let scope = Scope()
        let other = Scope()
        let one = scope.begin(Resumable<Int>("pay"))
        let two = scope.begin(Resumable<Int>("pay"))
        let text = scope.begin(Resumable<String>("pay"), policy: .reuse)
        let different = scope.begin(Resumable<Int>("refund"), policy: .replace)
        let separate = other.begin(Resumable<Int>("pay"), policy: .replace)
        let first = scope.begin(Resumable<Int>("pay"), policy: .reuse)
        let unused = Resumable<Int>("pay") {
            Step("unexpected") { Issue.record("Unused candidate started") }
        }
        #expect(scope.begin(unused, policy: .reuse) === first)
        #expect(unused.state == .idle)
        let second = scope.begin(Resumable<Int>("pay"), policy: .replace)
        #expect(first.state == .cancelled(.replaced))
        #expect(scope.begin(second, policy: .replace) === second)
        #expect(scope.begin(Resumable<Int>("pay"), policy: .reuse) === second)
        for live in [one, two, different, separate, second] {
            #expect(live.state == .awaitingResume)
        }
        #expect(text.state == .awaitingResume)
        first.resume(returning: 1)
        await #expect(throws: CancellationReason.replaced) { try await first.value }
        await scope.cancel()
        for stopped in [one, two, different, second] {
            #expect(stopped.state == .cancelled(.scopeEnded))
        }
        #expect(text.state == .cancelled(.scopeEnded))
        #expect(unused.state == .idle)
        #expect(separate.state == .awaitingResume)
        await other.cancel()
    }

    @Test("Rapid replacement joins prior teardown and buffers input even without an initial plan",
          arguments: [false, true], [false, true])
    func replacements(oldContinuation: Bool, newInitial: Bool) async throws {
        let scope = Scope()
        let entered = Resumable<CheckedContinuation<Void, Never>>("entered")
        let cleaned = Resumable<Void>("cleaned")
        let hold = Step("hold") {
            await withCheckedContinuation { entered.resume(returning: $0) }
            #expect(Task.isCancelled)
            cleaned.resume()
        }
        let old = scope.begin(Resumable<Int>("pay") {
            if !oldContinuation { hold }
        } resume: { _ in
            if oldContinuation { hold }
        }, policy: .replace)
        if oldContinuation { old.resume(returning: 1) }
        let release = try await entered.value
        let middle = scope.begin(Resumable<Int>("pay") {
            Step("unexpected") { Issue.record("Superseded work ran") }
        }, policy: .replace)
        let complete: @Sendable (Int) -> Step = { input in
            Step("complete") {
                #expect(cleaned.state == .completed)
                #expect(input == 3)
            }
        }
        let candidate = if newInitial {
            Resumable<Int>("pay") {
                Step("open") { #expect(cleaned.state == .completed) }
            } resume: { complete($0) }
        } else {
            Resumable<Int>("pay") { complete($0) }
        }
        let last = scope.begin(candidate, policy: .replace)
        #expect(old.state == .cancelled(.replaced))
        #expect(middle.state == .cancelled(.replaced))
        old.resume(returning: 9)
        middle.resume(returning: 2)
        last.resume(returning: 3)
        #expect(last.state == .running)
        release.resume()
        #expect(try await last.value == 3)
        #expect(last.state == .completed)
        await scope.cancel()
    }

    @Test("A continuation-only successor waits for a cancelled operation to drain")
    func callbackDuringTeardown() async throws {
        let scope = Scope()
        let entered = Resumable<CheckedContinuation<Void, Never>>("entered")
        let cleaned = Resumable<Void>("cleaned")
        let prior = scope.begin(Resumable<Int>("payment") {
            Step("present") {
                await withCheckedContinuation { entered.resume(returning: $0) }
                cleaned.resume()
            }
        }, policy: .reuse)
        let release = try await entered.value
        let cancelling = Task { await prior.cancel() }
        let deadline = TestDeadline("missing operation cancellation")
        while !prior.state.isTerminal {
            try deadline.check()
            await Task.yield()
        }
        let selected = scope.begin(Resumable<Int>("payment") { _ in
            Step("finish") { #expect(cleaned.state == .completed) }
        }, policy: .reuse)
        #expect(selected !== prior)
        selected.resume(with: .success(2))
        #expect(selected.state == .running)
        release.resume()
        await cancelling.value
        #expect(try await selected.value == 2)
        await scope.cancel()
    }

    @Test("Concurrent reuse starts one plan and cancelled readers leave other readers intact")
    func concurrentReuse() async throws {
        let scope = Scope()
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let operations = await withTaskGroup(of: Resumable<Int>.self) { group in
            for _ in 0..<32 {
                group.addTask {
                    scope.begin(Resumable<Int>("auth") {
                        Step("start") { starts.withLock { $0 += 1 } }
                    }, policy: .reuse)
                }
            }
            var results = [Resumable<Int>]()
            for await result in group { results.append(result) }
            return results
        }
        let selected = try #require(operations.first)
        #expect(operations.allSatisfy { $0 === selected })
        let first = Task { try await selected.value }
        let second = Task { try await selected.value }
        let deadline = TestDeadline("readers not registered")
        while selected.pendingWaiterCount != 2 {
            try deadline.check()
            await Task.yield()
        }
        first.cancel()
        await #expect(throws: CancellationReason.reader) { try await first.value }
        #expect(!selected.state.isTerminal)
        selected.resume(returning: 5)
        #expect(try await second.value == 5)
        #expect(starts.withLock { $0 } == 1)
        let fresh = scope.begin(Resumable<Int>("auth"), policy: .reuse)
        #expect(fresh !== selected)
        await scope.cancel()
    }

    @Test("Closing cancels every member before joining and rejects new work")
    func close() async throws {
        let scope = Scope()
        let entered = Resumable<CheckedContinuation<Void, Never>>("entered")
        let cleaned = Resumable<Void>("cleaned")
        let slow = scope.begin(Resumable<Void>("slow") {
            Step("hold") {
                await withCheckedContinuation { entered.resume(returning: $0) }
                cleaned.resume()
            }
        }, policy: .replace)
        let release = try await entered.value
        let queued = scope.begin(Resumable<Void>("slow") {
            Step("unexpected") { Issue.record("Closed scope started queued work") }
        }, policy: .replace)
        let other = scope.begin(Resumable<Int>("other"))
        let joins = (0..<2).map { _ in
            Task {
                await scope.cancel()
                #expect(cleaned.state == .completed)
            }
        }
        await #expect(throws: CancellationReason.scopeEnded) { try await other.value }
        #expect(slow.state == .cancelled(.replaced))
        #expect(queued.state == .cancelled(.scopeEnded))
        #expect(!cleaned.state.isTerminal)
        let rejected = scope.begin(Resumable<Void>("new") {
            Step("unexpected") { Issue.record("Closed scope started work") }
        })
        #expect(rejected.state == .cancelled(.scopeEnded))
        release.resume()
        for join in joins { await join.value }
        await scope.cancel()
    }

    @Test("A member may cancel its own scope without joining itself")
    func selfCancellation() async throws {
        let scope = Scope()
        let sibling = scope.begin(Resumable<Int>("sibling"))
        let member = scope.begin(Resumable<Void>("sign-out") {
            Step("close") { await scope.cancel() }
        })
        await #expect(throws: CancellationReason.scopeEnded) { try await member.value }
        await scope.cancel()
        #expect(sibling.state == .cancelled(.scopeEnded))
    }

    @Test("Scope ownership ends on settlement and deinitialization cancels pending operations")
    func lifetime() {
        var scope: Scope? = Scope()
        weak var retained: Resumable<Int>?
        do {
            retained = scope?.begin(Resumable<Int>("event"), policy: .reuse)
        }
        #expect(retained != nil)
        retained?.resume(returning: 1)
        #expect(retained == nil)
        let pending = Resumable<Int>("pending")
        #expect(scope?.begin(pending) === pending)
        scope = nil
        #expect(pending.state == .cancelled(.scopeEnded))
    }

    @Test("An already running plan cannot displace a matching member")
    func runningCandidate() async throws {
        let scope = Scope()
        let current = scope.begin(Resumable<Void>("pay"), policy: .reuse)
        let started = Resumable<Void>("started")
        let release = Resumable<Void>("release")
        let running = Resumable<Void>("pay") {
            Step("present") {
                started.resume()
                try await release.value
            }
        }
        let reader = Task { try await running.value }
        try await started.value
        #expect(scope.begin(running, policy: .replace) === running)
        #expect(scope.begin(Resumable<Void>("pay"), policy: .reuse) === current)
        await scope.cancel()
        #expect(current.state == .cancelled(.scopeEnded))
        #expect(scope.begin(running) === running)
        #expect(running.state == .running)
        running.resume()
        release.resume()
        try await reader.value
    }

    @Test("Another scope cannot take ownership or cancel a bound operation")
    func binding() async throws {
        let owner = Scope()
        let other = Scope()
        let payment = owner.begin(Resumable<Int>("pay"), policy: .reuse)
        let existing = other.begin(Resumable<Int>("pay"), policy: .replace)
        #expect(other.begin(payment, policy: .replace) === payment)
        #expect(existing.state == .awaitingResume)
        await other.cancel()
        #expect(other.begin(payment) === payment)
        #expect(payment.state == .awaitingResume)
        payment.resume(with: .failure(CallbackError.rejected))
        let retry = owner.begin(Resumable<Int>("pay"), policy: .reuse)
        #expect(owner.begin(payment, policy: .replace) === payment)
        #expect(retry !== payment)
        #expect(retry.state == .awaitingResume)
        await owner.cancel()
        await #expect(throws: CallbackError.self) { try await payment.value }
    }

    @Test("Closing settles siblings before notifying cancellation observers")
    func siblingDelivery() async {
        let scope = Scope()
        let first = scope.begin(Resumable<Int>("first"))
        let second = scope.begin(Resumable<Int>("second"))
        for (observed, sibling) in [(first, second), (second, first)] {
            _ = withObservationTracking {
                observed.state
            } onChange: {
                sibling.resume(with: .success(1))
            }
        }
        await scope.cancel()
        #expect(first.state == .cancelled(.scopeEnded))
        #expect(second.state == .cancelled(.scopeEnded))
    }

    @Test("Begins racing with close cannot escape cancellation")
    func concurrentClose() async {
        let scope = Scope()
        await withTaskGroup(of: Resumable<Int>?.self) { group in
            for index in 0..<32 {
                if index == 16 {
                    group.addTask {
                        await scope.cancel()
                        return nil
                    }
                }
                group.addTask {
                    scope.begin(Resumable<Int>("pay"), policy: index.isMultiple(of: 2) ? .replace : .reuse)
                }
            }
            var attempts = [Resumable<Int>]()
            for await attempt in group {
                if let attempt { attempts.append(attempt) }
            }
            #expect(attempts.allSatisfy {
                $0.state == .cancelled(.scopeEnded) || $0.state == .cancelled(.replaced)
            })
        }
    }

    @Test("A cancellation observer can synchronously reenter the scope")
    func reentry() async {
        let scope = Scope()
        let first = scope.begin(Resumable<Int>("pay"), policy: .replace)
        let next = Resumable<Int>("pay")
        _ = withObservationTracking {
            first.state
        } onChange: {
            let reused = scope.begin(Resumable<Int>("pay"), policy: .reuse)
            #expect(reused === next)
        }
        #expect(scope.begin(next, policy: .replace) === next)
        #expect(first.state == .cancelled(.replaced))
        #expect(next.state == .awaitingResume)
        await scope.cancel()
    }
}
