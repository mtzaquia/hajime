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

/// Registration, delivery and cancellation serialize with hierarchy changes.
@MainActor final class Waiters {
    typealias Deadline = ContinuousClock.Instant
    private struct Waiter {
        let key: Key?
        let deadline: Deadline?
        let continuation: CheckedContinuation<Void, any Error>
    }
    private var waiting: [UUID: Waiter] = [:]

    func wait(_ key: Key? = nil, until deadline: Deadline? = nil) async throws {
        if let deadline, deadline <= .now { throw Timeout() }
        let id = UUID()
        let alarm = Task {
            let warning = Deadline.now.advanced(by: .seconds(5))
            if let deadline, deadline <= warning {
                try await Task.sleep(until: deadline, clock: .continuous)
            } else {
                try await Task.sleep(until: warning, clock: .continuous)
                guard waiting[id] != nil else { return }
                Logger(subsystem: "eu.lelfe.hajime", category: "wait").warning(
                    "Still waiting for execution after 5s")
                guard let deadline else { return }
                try await Task.sleep(until: deadline, clock: .continuous)
            }
            waiting.removeValue(forKey: id)?.continuation.resume(throwing: Timeout())
        }
        defer { alarm.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiting[id] = Waiter(key: key, deadline: deadline, continuation: continuation)
                }
            } onCancel: {
                Task { @MainActor in
                    self.waiting.removeValue(forKey: id)?.continuation.resume(throwing: CancellationReason.reader)
                }
            }
        } catch {
            // Cancellation removal hops to the main actor. A synchronous stop
            // can wake the same waiter before that removal runs.
            if Task.isCancelled { throw CancellationReason.reader }
            throw error
        }
    }

    func wakeChildren() {
        for key in Set(waiting.values.compactMap(\.key)) { wake(key) }
    }

    func wake(_ key: Key? = nil, error: (any Error)? = nil, all: Bool = false) {
        for (id, waiter) in waiting where all || waiter.key == key {
            waiting[id] = nil
            if let deadline = waiter.deadline, deadline <= .now {
                waiter.continuation.resume(throwing: Timeout())
            } else if let error {
                waiter.continuation.resume(throwing: error)
            } else {
                waiter.continuation.resume()
            }
        }
    }
}

extension Outcome {
    var error: (any Error)? {
        switch self {
        case .finished: nil
        case .failed(let failure): failure.error
        case .cancelled(let cause): cause
        }
    }
}

extension CycleNode {
    func checkWait() throws {
        if Task.isCancelled { throw CancellationReason.reader }
        // A stopping execution joins every descendant before publishing its value.
        if closed && containsCaller { throw DependencyCycle() }
        if let caller = ExecutionOwner.current, caller.id == id, caller.blocks {
            throw DependencyCycle()
        }
    }
}

extension Execution where Definition: Cycle {
    /// Wait for this exact resident. Replacement ends this wait.
    public func ready(timeout: Duration? = nil) async throws where Definition: Resident {
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        while true {
            if Task.isCancelled { throw CancellationReason.reader }
            if isReady { return }
            if let error = outcome?.error { throw error }
            try node.checkWait()
            try await node.waiters.wait(until: deadline)
        }
    }

    /// Wait for a direct child, following replacements within a single deadline.
    @discardableResult
    public func ready<C: Resident & Swappable>(
        _ type: C.Type, timeout: Duration? = nil
    ) async throws -> Execution<C> where C.ID == ByType {
        try await ready(type, id: ByType(), timeout: timeout)
    }

    /// A missing child can be created later. A failed startup is replayed until replacement.
    @discardableResult
    public func ready<C: Resident & Swappable>(
        _ type: C.Type, id: C.ID, timeout: Duration? = nil
    ) async throws -> Execution<C> {
        let key = Key(type, id)
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        while true {
            if Task.isCancelled { throw CancellationReason.reader }
            if node.closed { throw CancellationReason.parentStopped }
            if let child = self[type, id: id] {
                if child.isReady { return child }
                try child.node.checkWait()
            } else if let error = node.failures[key] {
                throw error
            }
            // A wakeup is only a hint. The child may already have been replaced.
            try await node.waiters.wait(key, until: deadline)
        }
    }
}

extension Execution where Definition: Ephemeral {
    /// Wait for the result after cleanup. Cancelling this reader leaves the execution alone.
    public var value: Definition.Body.Output {
        get async throws {
            while !isTerminal {
                try node.checkWait()
                try await node.waiters.wait()
            }
            if Task.isCancelled { throw CancellationReason.reader }
            if let error = outcome?.error { throw error }
            return node.output! as! Definition.Body.Output
        }
    }
}
