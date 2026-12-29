import Foundation
import os

/// The timer and a failing branch race exactly once. Close the budget before
/// returning an error, even if reporting or sibling cleanup takes time.
final class Budget: Sendable {
    private enum State { case waiting, released, closed }
    private let state: OSAllocatedUnfairLock<State>

    init(_ duration: Duration) {
        state = OSAllocatedUnfairLock(initialState: duration > .zero ? .waiting : .released)
    }

    var released: Bool { state.withLock { $0 == .released } }
    func release() -> Bool {
        state.withLock {
            guard $0 == .waiting else { return false }
            $0 = .released
            return true
        }
    }

    func close() {
        state.withLock { if $0 == .waiting { $0 = .closed } }
    }
}

extension CycleNode {
    /// All unstructured tasks belong to the node. Join takes a stable snapshot
    /// once registration closes, including work released from startup.
    @discardableResult
    func launch(
        priority: TaskPriority? = nil, onRejection: (@MainActor () -> Void)? = nil,
        _ body: @escaping @MainActor @Sendable () async -> Void
    ) -> Task<Void, Never>? {
        guard !closed else { onRejection?(); return nil }
        let token = UUID()
        let prior = predecessor
        let task = Task(priority: priority) {
            defer { jobs[token] = nil }
            await prior?.value
            guard !closed, !Task.isCancelled else { onRejection?(); return }
            predecessor = nil
            await body()
        }
        jobs[token] = task
        return task
    }

    func start(_ instructions: [Instruction], owner: any Sendable, restoring: Bool = false) {
        progress.discover(instructions)
        launch {
            do {
                if restoring {
                    for op in instructions.operations { self.progress.report(UUID(), op.name, .skipped) }
                }
                let work = restoring ? Array(instructions.suffix(1)) : instructions
                let result = try await self.execute(work, owner: owner)
                guard !self.closed else { return }
                if case .initializing = self.phase {
                    self.transition(.ready)
                } else {
                    self.output = result
                    self.close(.finished)
                }
            } catch {
                let error = error.operationError
                if let reason = error as? CancellationReason { self.close(.cancelled(reason)) }
                else { self.close(.failed(Failure(error))) }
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
                try await withThrowingDiscardingTaskGroup { group in
                    for branch in branches {
                        group.addTask {
                            _ = try await self.execute(branch, owner: owner, budget: budget)
                        }
                    }
                }
            case .background(let duration, let nodes):
                try await background(nodes, duration: duration, owner: owner)
            case .awaiting(let build):
                if !suspension.accepted { transition(.awaiting) }
                guard !closed else { throw CancellationError() }
                let answer = try await suspension.wait()
                guard !closed else { throw CancellationError() }
                if case .awaiting = phase { transition(.running) }
                let continuation = build(answer)
                progress.discover(continuation)
                return try await execute(continuation, owner: owner)
            }
        }
        try Task.checkCancellation()
        return output
    }

    private func perform(
        _ op: Operation, owner: any Sendable, budget: Budget?
    ) async throws -> any Sendable {
        let execution = ExecutionOwner(id, required: true, budget: budget)
        let occurrence = UUID()
        let progress = self.progress
        let task = Task(priority: op.priority) {
            try await execution.run {
                for condition in op.conditions {
                    try Task.checkCancellation()
                    guard await condition() else {
                        await progress.report(occurrence, op.name, .skipped)
                        return () as any Sendable
                    }
                }
                try Task.checkCancellation()
                do {
                    await progress.begin(occurrence, op.name, budget)
                    try Task.checkCancellation()
                    let result = try await op.run(owner)
                    try Task.checkCancellation()
                    return result
                } catch {
                    budget?.close()
                    throw Task.isCancelled ? CancellationError() : error
                }
            }
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            if !progress.isSkipped(occurrence) { progress.report(occurrence, op.name, .succeeded) }
            return result
        } catch {
            if CancellationReason.isCancellation(error) {
                progress.report(occurrence, op.name, .cancelled)
            } else {
                progress.report(occurrence, op.name, .failed(Failure(error)), nonFatal: budget?.released == true)
            }
            throw error
        }
    }

    private func background(
        _ nodes: [Instruction], duration: Duration, owner: any Sendable
    ) async throws {
        let budget = Budget(duration)
        let channel = AsyncStream<Result<Void, any Error>>.makeStream()
        let deadline = ContinuousClock.now.advanced(by: duration)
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
        guard let driver else { throw CancellationError() }
        guard duration > .zero else { return }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            if budget.release() { progress.released(budget); channel.continuation.finish() }
        }
        defer { timer.cancel() }
        let result = await withTaskCancellationHandler {
            var iterator = channel.stream.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            driver.cancel()
        }
        try Task.checkCancellation()
        try result?.get()
    }
}

extension Array where Element == Instruction {
    var minimumPriority: TaskPriority? {
        operations.map(\.priority).min()
    }
}
