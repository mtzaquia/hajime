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

private actor BootSuspensionProbe {
    private var startCount = 0
    private var cancellationCount = 0
    private var isReleased = false
    private(set) var maximumActiveCount = 0
    private var activeCount = 0

    func hold() async throws {
        startCount += 1
        activeCount += 1
        maximumActiveCount = max(maximumActiveCount, activeCount)
        defer { activeCount -= 1 }

        do {
            let deadline = TestDeadline("!isReleased")
            while !isReleased {
                try deadline.check()
                try await Task.sleep(for: .milliseconds(1))
            }
        } catch is CancellationError {
            cancellationCount += 1
            throw CancellationError()
        }
    }

    func waitForStarts(_ expectedCount: Int) async throws {
        let deadline = TestDeadline("startCount < expectedCount")
        while startCount < expectedCount {
            try deadline.check()
            await Task.yield()
        }
    }

    func waitForCancellations(_ expectedCount: Int) async throws {
        let deadline = TestDeadline("cancellationCount < expectedCount")
        while cancellationCount < expectedCount {
            try deadline.check()
            await Task.yield()
        }
    }

    func release() {
        isReleased = true
    }
}

private actor RequiredTeardownProbe {
    private(set) var starts = 0
    private(set) var maximumActiveCount = 0
    private var activeCount = 0
    private var mayFinish = false

    func execute() async throws {
        starts += 1
        activeCount += 1
        maximumActiveCount = max(maximumActiveCount, activeCount)
        defer { activeCount -= 1 }
        // Deliberately retain the operation during cooperative teardown.
        let deadline = TestDeadline("required operation has not been released")
        while !mayFinish {
            try deadline.check()
            await Task.yield()
        }
    }

    func release() { mayFinish = true }
}

private enum ReadinessFailure: Error {
    case expected
}

@Suite("Bootstrap readiness")
struct BootstrapReadinessTests {
    @Test("A waiter can suspend before boot starts")
    func waitsFromIdleUntilReady() async throws {
        let probe = BootSuspensionProbe()
        let bootstrap = Bootstrap {
            Step("suspended") {
                try await probe.hold()
            }
        }

        #expect(bootstrap.state == .idle)
        #expect(!bootstrap.isReady)

        let waiter = Task {
            try await bootstrap.waitUntilReady()
        }
        bootstrap.start()
        try await probe.waitForStarts(1)

        #expect(bootstrap.state == .booting(attempt: 1))
        #expect(!bootstrap.isReady)

        await probe.release()
        try await waiter.value

        #expect(bootstrap.state == .ready)
        #expect(bootstrap.isReady)
    }

    @Test("Concurrent readiness waiters share one execution")
    func resumesConcurrentWaiters() async throws {
        let probe = BootSuspensionProbe()
        let bootstrap = Bootstrap {
            Step("suspended") {
                try await probe.hold()
            }
        }

        bootstrap.start()
        try await probe.waitForStarts(1)

        let waiters = (0..<20).map { _ in
            Task {
                try await bootstrap.waitUntilReady()
            }
        }

        await probe.release()
        for waiter in waiters {
            try await waiter.value
        }

        #expect(bootstrap.state == .ready)
    }

    @Test("Starting again supersedes the run without dropping waiters")
    func supersedesCurrentExecution() async throws {
        let probe = BootSuspensionProbe()
        let bootstrap = Bootstrap {
            Step("suspended") {
                try await probe.hold()
            }
        }
        let waiter = Task {
            try await bootstrap.waitUntilReady()
        }

        bootstrap.start()
        try await probe.waitForStarts(1)
        bootstrap.start()
        try await probe.waitForStarts(2)
        try await probe.waitForCancellations(1)

        #expect(bootstrap.state == .booting(attempt: 2))

        await probe.release()
        try await waiter.value

        #expect(bootstrap.state == .ready)
        #expect(bootstrap.isReady)
        #expect(await probe.maximumActiveCount == 1)
    }

    @Test("Concurrent start requests still form one readiness pipe")
    func serializesConcurrentStarts() async throws {
        let probe = BootSuspensionProbe()
        let bootstrap = Bootstrap {
            Step("suspended") {
                try await probe.hold()
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    bootstrap.start()
                }
            }
        }

        await probe.release()
        try await bootstrap.waitUntilReady()

        #expect(bootstrap.state == .ready)
        #expect(await probe.maximumActiveCount == 1)
    }

    @Test("Cancelling one waiter does not cancel boot")
    func isolatesWaiterCancellation() async throws {
        let probe = BootSuspensionProbe()
        let bootstrap = Bootstrap {
            Step("suspended") {
                try await probe.hold()
            }
        }

        bootstrap.start()
        try await probe.waitForStarts(1)

        let waiter = Task {
            try await bootstrap.waitUntilReady()
        }
        waiter.cancel()

        await expectExecutionError(.cancelled(.reader)) {
            try await waiter.value
        }
        #expect(bootstrap.state == .booting(attempt: 1))

        await probe.release()
        try await bootstrap.waitUntilReady()

        #expect(bootstrap.state == .ready)
    }

    @Test("A failure is observable through state and every waiter")
    func propagatesBootFailure() async throws {
        let bootstrap = Bootstrap {
            Step("failing") {
                throw ReadinessFailure.expected
            }
        }

        bootstrap.start()

        await expectExecutionError(.failed(ReadinessFailure.self)) {
            try await bootstrap.waitUntilReady()
        }
        await expectExecutionError(.failed(ReadinessFailure.self)) {
            try await bootstrap.waitUntilReady()
        }
        guard case .failed = bootstrap.state else {
            Issue.record("Expected boot to fail")
            return
        }
        #expect(!bootstrap.isReady)
    }

    @Test("Cancelling after readiness closes readiness")
    func revokesCompletedReadiness() async throws {
        let bootstrap = Bootstrap {
            Step("complete") {}
        }

        bootstrap.start()
        try await bootstrap.waitUntilReady()
        await bootstrap.cancel()

        #expect(bootstrap.state == .cancelled)
        #expect(!bootstrap.isReady)
        await expectExecutionError(.cancelled(.explicit)) { try await bootstrap.waitUntilReady() }
    }

    @Test("Explicit cancellation ends the pipe and its waiters")
    func cancelsExecutionAndWaiters() async throws {
        let probe = BootSuspensionProbe()
        let bootstrap = Bootstrap {
            Step("suspended") {
                try await probe.hold()
            }
        }

        bootstrap.start()
        try await probe.waitForStarts(1)
        let waiter = Task {
            try await bootstrap.waitUntilReady()
        }

        await bootstrap.cancel()

        await expectExecutionError(.cancelled(.explicit)) {
            try await waiter.value
        }
        try await probe.waitForCancellations(1)
        #expect(bootstrap.state == .cancelled)
        #expect(!bootstrap.isReady)
    }

    @Test("Cancelling a caller-owned plan joins its work")
    func planCancellation() async throws {
        let probe = BootSuspensionProbe()
        let plan = Plan { Step("suspended") { try await probe.hold() } }
        let run = Task { try await plan.run() }
        try await probe.waitForStarts(1)
        run.cancel()
        await expectExecutionError(.cancelled(.reader)) { try await run.value }
        try await probe.waitForCancellations(1)
    }

    @Test("An already cancelled plan never starts")
    func rejectsCancelledOwner() async throws {
        let plan = Plan { Step("never") { Issue.record("Unexpected execution") } }
        let owner = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await plan.run()
        }
        await expectExecutionError(.cancelled(.reader)) { try await owner.value }
    }

    @Test("Cancellation followed by restart still awaits required teardown")
    func serializesRestartAfterCancellation() async throws {
        let probe = RequiredTeardownProbe()
        let bootstrap = Bootstrap(instrumentation: .disabled) {
            Step("required") { try await probe.execute() }
        }
        bootstrap.start()
        let deadline = TestDeadline("required operation has not started")
        while await probe.starts == 0 {
            try deadline.check()
            await Task.yield()
        }
        let joined = Task { await bootstrap.cancel() }
        while bootstrap.state != .cancelled {
            try deadline.check()
            await Task.yield()
        }
        bootstrap.start()
        // Give a wrongly detached replacement an opportunity to enter the gate.
        try await Task.sleep(for: .milliseconds(50))
        await probe.release()
        await joined.value
        try await bootstrap.waitUntilReady()
        #expect(await probe.starts == 2)
        #expect(await probe.maximumActiveCount == 1)
    }

    @Test("Already-cancelled waiters reject cached readiness outcomes",
          arguments: [false, true])
    func cancelsWaiterBeforeReplayingResult(fails: Bool) async {
        let bootstrap = Bootstrap(instrumentation: .disabled) {
            Step("outcome") {
                if fails { throw ReadinessFailure.expected }
            }
        }
        _ = try? await bootstrap.startAndWait()
        let waiter = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await bootstrap.waitUntilReady()
        }
        await expectExecutionError(.cancelled(.reader)) {
            try await waiter.value
        }
    }
}
