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

private enum PhaseError: Error, Equatable {
    case initial, callback, continuation
}

private func eventually(
    _ description: String,
    _ condition: @Sendable () -> Bool
) async throws {
    let deadline = TestDeadline(description)
    while !condition() {
        try deadline.check()
        await Task.yield()
    }
}

@MainActor
private final class AccessService {
    var gate = Resumable<Void>("unlock")
    var unlocked: Step<any Error> {
        Step("unlock") { @MainActor in try await self.gate.value }
    }
}

@Suite("Resumable operations")
struct ResumablePlanTests {
    @Test("Restored input can arrive in a boot step or from outside during initialization",
          arguments: [false, true])
    func deliveryDuringBoot(insideBoot: Bool) async throws {
        let owner = OSAllocatedUnfairLock(initialState: Bootstrap?.none)
        defer { owner.withLock { $0 = nil } }
        let hold = Resumable<Void>("hold")
        let restored = Resumable<Int>("restored") { _ in
            Step("ready") { try await owner.withLock { $0 }?.waitUntilReady() }
        }
        let boot = Bootstrap {
            Step("deliver") { if insideBoot { restored.resume(returning: 42) } }
            hold
        }
        owner.withLock { $0 = boot }
        boot.start()
        try await eventually("boot did not reach hold") { hold.pendingWaiterCount == 1 }
        if !insideBoot { restored.resume(returning: 42) }
        try await eventually("callback did not attempt readiness") {
            boot.pendingReadinessCount == 1 || restored.state != .resuming
        }
        hold.resume()
        #expect(try await restored.value == 42)
        try await boot.waitUntilReady()
    }

    @Test("A continuation that outlives its initiating boot can cancel the current attempt")
    func independentCancellation() async throws {
        let owner = OSAllocatedUnfairLock(initialState: Bootstrap?.none)
        defer { owner.withLock { $0 = nil } }
        let ready = Resumable<Void>("cancel-now")
        let restored = Resumable<Void>("restored") { _ in
            ready
            Step("cancel") { await owner.withLock { $0 }?.cancel() }
        }
        let boot = Bootstrap { Step("deliver") { restored.resume() } }
        owner.withLock { $0 = boot }
        try await boot.startAndWait()
        try await boot.startAndWait()
        ready.resume()
        try await restored.value
        #expect(boot.state == .cancelled)
    }

    @Test("A bootstrap started by a resumable owns its own execution")
    func bootstrapFromResumable() async throws {
        let owner = OSAllocatedUnfairLock(initialState: Resumable<Void>?.none)
        defer { owner.withLock { $0 = nil } }
        let boot = Bootstrap {
            Step("wait") { try await owner.withLock { $0 }?.value }
        }
        let request = Resumable<Void>("request") { Step("start") { boot.start() } }
        owner.withLock { $0 = request }
        let reader = Task { try await request.value }
        try await eventually("missing second reader") {
            if case .failed = boot.state { return true }
            return request.pendingWaiterCount == 2
        }
        request.resume()
        try await reader.value
        try await boot.waitUntilReady()
    }

    @Test("Released work can await readiness without joining itself on cancellation")
    func releasedWorkWaits() async throws {
        let owner = OSAllocatedUnfairLock(initialState: Bootstrap?.none)
        defer { owner.withLock { $0 = nil } }
        let gate = Resumable<Void>("gate")
        let done = Resumable<Void>("done")
        let boot = Bootstrap {
            Background {
                Step("wait") {
                    let current = try #require(owner.withLock { $0 })
                    try await current.waitUntilReady()
                    await current.cancel()
                    done.resume()
                }
            }
            gate
        }
        owner.withLock { $0 = boot }
        boot.start()
        try await eventually("background wait never registered") {
            boot.pendingReadinessCount == 1 || !boot.nonFatalFailures.isEmpty
        }
        gate.resume()
        try await eventually("released step did not finish") { !boot.hasBackgroundWork }
        #expect(done.state == .completed)
        #expect(boot.state == .cancelled)
        #expect(boot.nonFatalFailures.isEmpty)
    }

    @Test("A reusable service step reads the current gate on every execution")
    @MainActor
    func repeatedUnlock() async throws {
        let service = AccessService()
        let plan = Plan { service.unlocked }
        service.gate.resume()
        try await plan.run()
        let previous = service.gate
        let current = Resumable<Void>("unlock")
        service.gate = current
        let consumer = Task { try await plan.run() }
        try await eventually("the reused plan captured the first gate") { current.pendingWaiterCount == 1 }
        previous.resume()
        #expect(current.state == .awaitingResume)
        current.resume()
        try await consumer.value
    }

    @Test("A replacement boot joins an in-flight registration without repeating it")
    func replacement() async throws {
        let hold = Resumable<Void>("allow-registration")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let token = Resumable<Int>("token") {
            Step("register") { calls.withLock { $0 += 1 } }
            hold
        }
        let boot = Bootstrap {
            Step("push") {
                let received = try await token.value
                #expect(received == 1)
            }
        }
        boot.start()
        try await eventually("no initial registration") { hold.pendingWaiterCount == 1 }
        boot.start()
        token.resume(returning: 1)
        hold.resume()
        try await boot.waitUntilReady()
        #expect(token.state == .completed)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test("A synchronously delivered callback is buffered inside initial work")
    func synchronousCallback() async throws {
        let owner = OSAllocatedUnfairLock(initialState: Resumable<Int>?.none)
        let token = Resumable<Int>("token") {
            Step("register") { @MainActor in
                owner.withLock { $0 }?.resume(returning: 42)
            }
        }
        owner.withLock { $0 = token }
        #expect(try await token.value == 42)
        owner.withLock { $0 = nil }
    }

    @Test("Parallel event failures release sibling waits without cancelling the shared event")
    func parallelWaits() async throws {
        let slow = Resumable<Void>("slow")
        let failure = Resumable<Void>("failure")
        let plan = Plan {
            Parallel {
                slow
                failure
            }
        }
        let run = Task { try await plan.run() }
        try await eventually("missing parallel readers") {
            slow.pendingWaiterCount == 1 && failure.pendingWaiterCount == 1
        }
        failure.resume(throwing: PhaseError.callback)
        await expectExecutionError(.failed(PhaseError.callback)) { try await run.value }
        #expect(slow.pendingWaiterCount == 0)
        #expect(slow.state == .awaitingResume)
        slow.resume()
        try await slow.value
    }

    @Test("Competing callbacks run the continuation once on its declared actor")
    func duplicateCallbacks() async throws {
        let consumed = OSAllocatedUnfairLock(initialState: [Int]())
        let request = Resumable<Int>("request") { @MainActor input in
            Step("consume") { @MainActor in
                consumed.withLock { $0.append(input) }
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for value in 0..<100 {
                group.addTask { request.resume(returning: value) }
            }
        }
        let value = try await request.value
        #expect(consumed.withLock { $0 } == [value])
    }

    @Test("Callback and cancellation races preserve the same terminal result")
    func racingCancellation() async throws {
        for _ in 0..<50 {
            let operation = Resumable<Int>("request")
            let first = Task { try await operation.value }
            let second = Task { try await operation.value }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { operation.resume(returning: 11) }
                group.addTask { await operation.cancel() }
            }
            switch operation.state {
            case .completed:
                #expect(try await first.value == 11)
                #expect(try await second.value == 11)
            case .cancelled:
                await expectExecutionError(.cancelled(.explicit)) { try await first.value }
                await expectExecutionError(.cancelled(.explicit)) { try await second.value }
            default:
                Issue.record("Missing terminal state")
            }
            #expect(operation.pendingWaiterCount == 0)
        }
    }

    @Test("The first reader launches the initial plan once across concurrent requests")
    func lazyStart() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let token = Resumable<Int>("push") {
            Step("register") { count.withLock { $0 += 1 } }
        }
        #expect(token.state == .idle)
        #expect(count.withLock { $0 } == 0)
        let readers = (0..<32).map { _ in Task { try await token.value } }
        try await eventually("initial phase") {
            token.state == .awaitingResume && token.pendingWaiterCount == readers.count
        }
        token.resume(returning: 42)
        for reader in readers { #expect(try await reader.value == 42) }
        #expect(try await token.value == 42)
        #expect(count.withLock { $0 } == 1)
        #expect(token.state == .completed)
    }

    @Test("Receiving input before or during initial work never bypasses either plan",
          arguments: [false, true])
    func bufferedInput(beforeStart: Bool) async throws {
        let initial = Resumable<Void>("opening")
        let confirmation = Resumable<Void>("confirming")
        let trace = OSAllocatedUnfairLock(initialState: [String]())
        let linking = Resumable<Int>("linking") {
            Step("open") { trace.withLock { $0.append("open") } }
            initial
        } resume: { input in
            Step("confirm") { trace.withLock { $0.append("confirm-\(input)") } }
            confirmation
        }
        if beforeStart { linking.resume(returning: 9) }
        #expect(linking.state == .idle)
        let result = Task { try await linking.value }
        try await eventually("missing initial wait") { initial.pendingWaiterCount == 1 }
        linking.resume(returning: 9)
        linking.resume(throwing: PhaseError.callback)
        #expect(linking.state == .running)
        #expect(trace.withLock { $0 } == ["open"])
        initial.resume()
        try await eventually("missing continuation wait") { confirmation.pendingWaiterCount == 1 }
        #expect(linking.state == .resuming)
        #expect(linking.pendingWaiterCount == 1)
        linking.resume(returning: 10)
        confirmation.resume()
        #expect(try await result.value == 9)
        #expect(try await linking.value == 9)
        #expect(trace.withLock { $0 } == ["open", "confirm-9"])
        #expect(linking.state == .completed)
    }

    @Test("A restored callback runs without readers and waits for cold launch")
    func continuationOnly() async throws {
        let boot = Bootstrap {}
        let accepted = OSAllocatedUnfairLock(initialState: [Int]())
        let linking = Resumable<Int>("restored") { input in
            boot.readiness
            Step("confirm") { accepted.withLock { $0.append(input) } }
        }
        #expect(linking.state == .awaitingResume)
        linking.resume(returning: 13)
        linking.resume(returning: 99)
        #expect(linking.state == .resuming)
        #expect(accepted.withLock { $0.isEmpty })
        boot.start()
        try await eventually("continuation did not run") { linking.state == .completed }
        #expect(accepted.withLock { $0 } == [13])
        #expect(try await linking.value == 13)
    }

    @Test("An initial error overrides a buffered callback", arguments: [false, true])
    func initialFailure(callbackFails: Bool) async throws {
        let request = Resumable<Int>("request") {
            Step("open") { throw PhaseError.initial }
        } resume: { _ in
            Step("unexpected") { Issue.record("Continuation ran after failure") }
        }
        if callbackFails { request.resume(throwing: PhaseError.callback) }
        else { request.resume(returning: 1) }
        await expectExecutionError(.failed(PhaseError.initial)) { try await request.value }
        await request.cancel()
        await expectExecutionError(.failed(PhaseError.initial)) { try await request.value }
        guard case .failed(let failure) = request.state else {
            Issue.record("Expected failure")
            return
        }
        #expect(failure.error as? PhaseError == .initial)
        #expect(failure.errorType == "PhaseError")
    }

    @Test("Callback failure skips the continuation and is replayed")
    func callbackFailure() async {
        let request = Resumable<Int>("request") { _ in
            Step("unexpected") { Issue.record("Continuation ran after failure") }
        }
        request.resume(throwing: PhaseError.callback)
        request.resume(returning: 1)
        await expectExecutionError(.failed(PhaseError.callback)) { try await request.value }
    }

    @Test("A continuation failure replaces the input for all readers")
    func continuationFailure() async {
        let request = Resumable<Int>("request") { _ in
            Step("handle") { throw PhaseError.continuation }
        }
        request.resume(returning: 2)
        await expectExecutionError(.failed(PhaseError.continuation)) { try await request.value }
        await expectExecutionError(.failed(PhaseError.continuation)) { try await request.value }
    }

    @Test("A cancelled reader neither starts an operation nor consumes a cached result")
    func alreadyCancelled() async {
        let lazy = Resumable<Void>("lazy") {
            Step("unexpected") { Issue.record("Initial work started") }
        }
        let cached = Resumable<Void>("cached")
        cached.resume()
        for request in [lazy, cached] {
            let reader = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await request.value
            }
            await expectExecutionError(.cancelled(.reader)) { try await reader.value }
        }
        #expect(lazy.state == .idle)
        #expect(cached.state == .completed)
    }

    @Test("The last waiter can leave while owned work continues")
    func noReaders() async throws {
        let first = Resumable<Void>("first")
        let request = Resumable<Int>("request") { first }
        let reader = Task { try await request.value }
        try await eventually("missing initial wait") { first.pendingWaiterCount == 1 }
        reader.cancel()
        await expectExecutionError(.cancelled(.reader)) { try await reader.value }
        #expect(request.pendingWaiterCount == 0)
        #expect(request.state == .running)
        request.resume(returning: 4)
        first.resume()
        try await eventually("lost result") { request.state == .completed }
        #expect(try await request.value == 4)
    }

    @Test("Cancellation before startup or callback is permanent", arguments: [false, true])
    func cancelPending(lazy: Bool) async {
        let request = lazy ? Resumable<Void>("lazy") {
            Step("unexpected") { Issue.record("Unexpected initial work") }
        } : Resumable<Void>("waiting")
        await request.cancel()
        request.resume()
        #expect(request.state == .cancelled(.explicit))
        await expectExecutionError(.cancelled(.explicit)) { try await request.value }
    }

    @Test("Cancelling the operation drains active work in either phase",
          arguments: [false, true])
    func joinsTeardown(inContinuation: Bool) async throws {
        let blocked = OSAllocatedUnfairLock(initialState: true)
        let cancelling = OSAllocatedUnfairLock(initialState: false)
        let completed = OSAllocatedUnfairLock(initialState: false)
        let started = Resumable<Void>("started")
        let step = Step("work") {
            started.resume()
            let deadline = TestDeadline("missing release")
            while blocked.withLock({ $0 }) {
                if Task.isCancelled { cancelling.withLock { $0 = true } }
                try deadline.check()
                await Task.yield()
            }
            completed.withLock { $0 = true }
        }
        let work = Plan { step }
        let request = Resumable<Int>("request") {
            if !inContinuation { work }
        } resume: { _ in
            if inContinuation { work }
        }
        request.resume(returning: 2)
        let reader = Task { try await request.value }
        try await started.value
        let cancel = Task {
            await request.cancel()
            #expect(completed.withLock { $0 })
        }
        try await eventually("missing cancellation") { cancelling.withLock { $0 } }
        #expect(request.state == .cancelled(.explicit))
        await expectExecutionError(.cancelled(.explicit)) { try await reader.value }
        let again = Task {
            await request.cancel()
            #expect(completed.withLock { $0 })
        }
        blocked.withLock { $0 = false }
        await cancel.value
        await again.value
        await expectExecutionError(.cancelled(.explicit)) { try await request.value }
    }

    @Test("A direct self-wait fails and self-cancellation returns")
    func selfDependency() async {
        let owner = OSAllocatedUnfairLock(initialState: Resumable<Void>?.none)
        let request = Resumable<Void>("cycle") {
            Step("wait") { try await owner.withLock { $0 }!.value }
        }
        owner.withLock { $0 = request }
        await expectExecutionError(.dependencyCycle) { try await request.value }
        let cancel = Resumable<Void>("cancel") {
            Step("cancel") { await owner.withLock { $0 }?.cancel() }
        }
        owner.withLock { $0 = cancel }
        await expectExecutionError(.cancelled(.explicit)) { try await cancel.value }
        await cancel.cancel()
        owner.withLock { $0 = nil }
    }

    @Test("State participates in observation and supports synchronous re-entry")
    func observation() async throws {
        let request = Resumable<Int>("callback")
        let changed = OSAllocatedUnfairLock(initialState: false)
        _ = withObservationTracking {
            request.state
        } onChange: {
            _ = request.state
            changed.withLock { $0 = true }
        }
        request.resume(returning: 7)
        #expect(changed.withLock { $0 })
        #expect(try await request.value == 7)
    }
}
