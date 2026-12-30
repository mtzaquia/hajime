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

/// Failure fixes the decision before reporting or sibling cleanup. The timer
/// only wakes the startup task and may run later than the actual deadline.
final class Budget: Sendable {
    let deadline: ContinuousClock.Instant
    private let closedEarly = OSAllocatedUnfairLock(initialState: false)

    init(_ duration: Duration) {
        deadline = .now.advanced(by: duration)
    }

    var released: Bool {
        closedEarly.withLock { !$0 && ContinuousClock.now >= deadline }
    }

    func close() {
        closedEarly.withLock {
            if ContinuousClock.now < deadline { $0 = true }
        }
    }
}

extension CycleNode {
    /// All unstructured tasks belong to the node. Join takes a stable snapshot
    /// once registration closes, including work released from startup.
    @discardableResult
    func launch(
        priority: TaskPriority? = nil,
        _ body: @escaping @MainActor @Sendable () async -> Void
    ) -> Task<Void, Never>? {
        guard !closed else { return nil }
        let token = UUID()
        let prior = predecessor
        let task = Task(priority: priority) {
            defer { jobs[token] = nil }
            await prior?.value
            guard !closed, !Task.isCancelled else { return }
            predecessor = nil
            await body()
        }
        jobs[token] = Job(task: task, withdraw: nil)
        return task
    }

    func start(_ instructions: [Instruction], owner: any Sendable, from position: StartPosition? = nil) {
        executionSpan = timing.begin(resident ? .startup : .execution)
        progress.discover(instructions)
        launch {
            do {
                let work: [Instruction]
                if case .awaiting = position {
                    self.timing.info.log(.restored)
                    for op in instructions.operations { self.progress.report(UUID(), op.name, .skipped) }
                    work = Array(instructions.suffix(1))
                } else {
                    work = instructions
                }
                let result = try await self.execute(work, owner: owner)
                guard !self.closed else { return }
                if case .initializing = self.phase {
                    self.transition(.ready)
                } else {
                    self.output = result
                    self.close(.finished)
                }
            } catch {
                // A request can report .reader to its caller. Propagating that
                // cause out of a step cancels the execution itself.
                let outcome = Outcome(failure: error)
                if case .cancelled(.reader) = outcome {
                    self.close(.cancelled(.explicit))
                } else {
                    self.close(outcome)
                }
            }
        }
    }

    private func execute(
        _ instructions: [Instruction], owner: any Sendable, budget: Budget? = nil
    ) async throws -> any Sendable {
        var output: any Sendable = ()
        for instruction in instructions {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            switch instruction {
            case .step(let op):
                output = try await perform(op, owner: owner, budget: budget)
            case .parallel(let branches):
                timing.info.log(.parallel(count: branches.count, started: true))
                defer { timing.info.log(.parallel(count: branches.count, started: false)) }
                try await withThrowingDiscardingTaskGroup { group in
                    for branch in branches {
                        group.addTask {
                            _ = try await self.execute([branch], owner: owner, budget: budget)
                        }
                    }
                }
            case .background(let duration, let nodes):
                try await background(nodes, duration: duration, owner: owner)
            case .awaiting:
                let build = try await waitForAnswer()
                if case .awaiting = phase { transition(.running) }
                // A state observer can replace this execution synchronously.
                guard !closed else { throw CancellationError() }
                let continuation = build()
                guard !closed else { throw CancellationError() }
                progress.discover(continuation)
                return try await execute(continuation, owner: owner)
            }
        }
        try Task.checkCancellation()
        return output
    }

    private func waitForAnswer() async throws -> Interceptor.Build {
        guard let answers = suspension?.answers else { throw CancellationError() }
        let span = answers.isOpen ? timing.begin(.awaiting) : nil
        if answers.isOpen { transition(.awaiting) }
        do {
            guard !closed else { throw CancellationError() }
            answers.prepared()
            let answer = try await answers.result().get()
            span?.finish(.succeeded)
            return answer
        } catch {
            span?.finish(.cancelled)
            throw error
        }
    }

    private func perform(
        _ op: Operation, owner: any Sendable, budget: Budget?
    ) async throws -> any Sendable {
        let execution = ExecutionOwner(id, required: true, budget: budget)
        let timing = self.timing
        let occurrence = UUID()
        let progress = self.progress
        let task = Task(priority: op.priority) {
            try await execution.run {
                for condition in op.conditions {
                    try Task.checkCancellation()
                    guard await condition() else {
                        timing.info.log(.skipped(op.name))
                        await progress.report(occurrence, op.name, .skipped)
                        return () as any Sendable
                    }
                }
                try Task.checkCancellation()
                await progress.begin(occurrence, op.name, budget)
                let span = timing.begin(.step(name: op.name, priority: op.priority))
                do {
                    try Task.checkCancellation()
                    let result = try await op.run(owner)
                    try Task.checkCancellation()
                    span?.finish(.succeeded)
                    await progress.report(occurrence, op.name, .succeeded)
                    return result
                } catch {
                    budget?.close()
                    span?.finish(.init(Task.isCancelled ? CancellationError() : error))
                    throw Task.isCancelled ? CancellationError() : error
                }
            }
        }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            if CancellationReason.isCancellation(error) {
                progress.report(occurrence, op.name, .cancelled)
            } else {
                if budget?.released == true {
                    logger.warning(
                        "Background step failed: \(op.name, privacy: .public) \(String(reflecting: type(of: error)), privacy: .public)"
                    )
                }
                progress.report(occurrence, op.name, .failed(Failure(error)), nonFatal: budget?.released == true)
            }
            throw error
        }
    }

    private func background(
        _ nodes: [Instruction], duration: Duration, owner: any Sendable
    ) async throws {
        let channel = AsyncStream<Result<Void, any Error>>.makeStream()
        let span = duration > .zero ? timing.begin(.readinessBudget) : nil
        let budget = Budget(duration)
        let driver = launch(priority: nodes.minimumPriority) {
            let result: Result<Void, any Error>
            do {
                _ = try await self.execute(nodes, owner: owner, budget: budget)
                result = .success(())
            } catch { result = .failure(error) }
            budget.close()
            if !budget.released { channel.continuation.yield(result) }
            channel.continuation.finish()
        }
        guard let driver else {
            span?.finish(.cancelled)
            throw CancellationError()
        }
        guard duration > .zero else { return }
        let timer = Task {
            try await Task.sleep(until: budget.deadline, clock: .continuous)
            if budget.released {
                progress.released(budget)
                channel.continuation.finish()
            }
        }
        defer { timer.cancel() }
        let result = await withTaskCancellationHandler {
            var iterator = channel.stream.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            driver.cancel()
        }
        if Task.isCancelled {
            span?.finish(.cancelled)
            throw CancellationError()
        }
        switch result {
        case .failure(let error):
            span?.finish(.init(error))
            throw error
        case .success: span?.finish(.succeeded)
        case nil: span?.finish(.releasedReadiness)
        }
    }
}

extension Array where Element == Instruction {
    var minimumPriority: TaskPriority? {
        operations.map(\.priority).min()
    }
}
