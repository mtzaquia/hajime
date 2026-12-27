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

private actor ExecutionTrace {
    private(set) var events: [String] = []
    private var activeCount = 0
    private(set) var maximumActiveCount = 0

    func append(_ event: String) {
        events.append(event)
    }

    func begin(_ event: String) {
        activeCount += 1
        maximumActiveCount = max(maximumActiveCount, activeCount)
        events.append("\(event)-started")
    }

    func end(_ event: String) {
        events.append("\(event)-finished")
        activeCount -= 1
    }
}

private actor PriorityProbe {
    private var recordedPriority: TaskPriority?

    func record(_ priority: TaskPriority) {
        recordedPriority = priority
    }

    func next() async throws -> TaskPriority {
        let deadline = TestDeadline("recordedPriority == nil")
        while recordedPriority == nil {
            try deadline.check()
            await Task.yield()
        }
        return try #require(recordedPriority)
    }
}

private enum TestFailure: Error {
    case expected
}

@Suite("Boot plan DSL")
struct BootPlanDSLTests {
    @Test("Steps request user-initiated priority by default")
    func requestsUserInitiatedPriorityByDefault() async throws {
        let priority = try await recordedPriority(for: nil)

        #expect(priority == .userInitiated)
    }

    @Test("Steps can request another execution priority")
    func requestsCustomPriority() async throws {
        let priority = try await recordedPriority(for: .utility)

        #expect(priority == .utility)
    }

    @Test("Root steps execute in declaration order")
    func executesRootStepsSequentially() async throws {
        let trace = ExecutionTrace()
        let plan = Plan {
            Step("first") {
                await trace.append("first")
            }
            Step("second") {
                await trace.append("second")
            }
            Step("third") {
                await trace.append("third")
            }
        }

        try await plan.run()

        #expect(await trace.events == ["first", "second", "third"])
    }

    @Test("Parallel children overlap and the surrounding sequence waits")
    func executesParallelChildrenConcurrently() async throws {
        let trace = ExecutionTrace()
        let plan = Plan {
            Step("before") {
                await trace.append("before")
            }

            Parallel {
                Step("session") {
                    await trace.begin("session")
                    try await Task.sleep(for: .milliseconds(40))
                    await trace.end("session")
                }
                Step("configuration") {
                    await trace.begin("configuration")
                    try await Task.sleep(for: .milliseconds(40))
                    await trace.end("configuration")
                }
            }

            Step("after") {
                await trace.append("after")
            }
        }

        try await plan.run()

        let events = await trace.events
        #expect(events.first == "before")
        #expect(events.last == "after")
        #expect(await trace.maximumActiveCount == 2)
    }

    @Test("A thrown error skips later sequential steps")
    func stopsSequentialExecutionAfterFailure() async {
        let trace = ExecutionTrace()
        let plan = Plan {
            Step("failing") {
                throw TestFailure.expected
            }
            Step("skipped") {
                await trace.append("skipped")
            }
        }

        await expectExecutionError(.failed(TestFailure.self)) {
            try await plan.run()
        }
        #expect(await trace.events.isEmpty)
    }

    @Test("Extracted plans compose into the surrounding sequence")
    func composesNestedPlans() async throws {
        let trace = ExecutionTrace()
        let nested = Plan {
            Step("nested-first") {
                await trace.append("nested-first")
            }
            Step("nested-second") {
                await trace.append("nested-second")
            }
        }
        let plan = Plan {
            Step("before") {
                await trace.append("before")
            }
            nested
            Step("after") {
                await trace.append("after")
            }
        }

        try await plan.run()

        #expect(await trace.events == [
            "before",
            "nested-first",
            "nested-second",
            "after",
        ])
    }

    @Test("An extracted plan remains sequential inside a parallel group")
    func preservesExtractedPlanGroupingInsideParallel() async throws {
        let trace = ExecutionTrace()
        let nested = Plan {
            Step("nested-first") {
                await trace.append("nested-first")
            }
            Step("nested-second") {
                await trace.append("nested-second")
            }
        }
        let plan = Plan {
            Parallel {
                nested
                Step("sibling") {
                    await trace.append("sibling")
                }
            }
        }

        try await plan.run()

        let events = await trace.events
        let firstIndex = try #require(events.firstIndex(of: "nested-first"))
        let secondIndex = try #require(events.firstIndex(of: "nested-second"))
        #expect(firstIndex < secondIndex)
    }

    @Test("A parallel failure cancels an unfinished sibling")
    func cancelsParallelSiblingAfterFailure() async {
        let trace = ExecutionTrace()
        let plan = Plan {
            Parallel {
                Step("failing") {
                    try await Task.sleep(for: .milliseconds(20))
                    throw TestFailure.expected
                }
                Step("unfinished") {
                    do {
                        try await Task.sleep(for: .seconds(10))
                    } catch is CancellationError {
                        await trace.append("cancelled")
                        throw CancellationError()
                    }
                }
            }
        }

        await expectExecutionError(.failed(TestFailure.self)) {
            try await plan.run()
        }
        #expect(await trace.events == ["cancelled"])
    }

    @Test("Conditionals and loops preserve declaration order")
    func supportsStandardBuilderControlFlow() async throws {
        let trace = ExecutionTrace()
        let includesConditionalStep = true
        let names = ["loop-one", "loop-two"]
        let plan = Plan {
            if includesConditionalStep {
                Step("conditional") {
                    await trace.append("conditional")
                }
            }

            for name in names {
                Step(name) {
                    await trace.append(name)
                }
            }
        }

        try await plan.run()

        #expect(await trace.events == ["conditional", "loop-one", "loop-two"])
    }

    private func recordedPriority(
        for priority: TaskPriority?
    ) async throws -> TaskPriority {
        let probe = PriorityProbe()
        let step: Step<any Error>
        if let priority {
            step = Step("priority", priority: priority) {
                await probe.record(Task.currentPriority)
            }
        } else {
            step = Step("priority") {
                await probe.record(Task.currentPriority)
            }
        }

        let plan = Plan {
            step
        }
        let runTask = Task.detached(priority: .background) {
            try await plan.run()
        }

        let recordedPriority = try await probe.next()
        try await runTask.value
        return recordedPriority
    }
}
