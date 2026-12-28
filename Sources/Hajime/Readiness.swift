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

// A wait stays registered on its original owner through any number of replacements.
// Registration, expiry, cancellation and delivery all serialize on the main actor.
@MainActor
final class Readiness<Value: Sendable> {
    private typealias Outcome = Result<Value, any Error>

    private struct Waiter {
        let deadline: ContinuousClock.Instant?
        let continuation: CheckedContinuation<Outcome, Never>
    }

    private var waiting: [String: [UUID: Waiter]] = [:]

    func wait(
        for name: String, timeout: Duration?,
        missing: @escaping @MainActor () -> Bool = { false }
    ) async throws -> Value {
        let start = ContinuousClock.now
        let deadline = timeout.map { start.advanced(by: $0) }
        if let deadline, deadline <= start { throw Hajime.Timeout() }
        let id = UUID()
        let warning = start.advanced(by: .seconds(5))
        let timer = Task {
            if deadline.map({ warning < $0 }) ?? true {
                try await Task.sleep(until: warning, clock: .continuous)
                guard waiting[name]?[id] != nil else { return }
                hajimeLog.hajimeWarning(.slowReadiness(name: name, missing: missing()))
            }
            if let deadline {
                try await Task.sleep(until: deadline, clock: .continuous)
                reject(id, for: name, with: Hajime.Timeout())
            }
        }
        defer { timer.cancel() }
        let outcome: Outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting[name, default: [:]][id] = Waiter(deadline: deadline, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in self.reject(id, for: name, with: CancellationReason.reader) }
        }
        // The owner can resolve a wait on the same turn that cancels its reader,
        // before the cancellation handler's hop to the main actor.
        if Task.isCancelled { throw CancellationReason.reader }
        return try outcome.get()
    }

    private func reject(_ id: UUID, for name: String, with error: any Error) {
        guard let waiter = waiting[name]?.removeValue(forKey: id) else { return }
        if waiting[name]?.isEmpty == true { waiting[name] = nil }
        waiter.continuation.resume(returning: .failure(error))
    }

    func resolve(_ name: String, with result: Result<Value, any Error>) {
        guard let waiters = waiting.removeValue(forKey: name) else { return }
        let now = ContinuousClock.now
        for waiter in waiters.values {
            if let deadline = waiter.deadline, deadline <= now {
                waiter.continuation.resume(returning: .failure(Hajime.Timeout()))
            } else {
                waiter.continuation.resume(returning: result)
            }
        }
    }

    func close() {
        for name in waiting.keys {
            resolve(name, with: .failure(CancellationReason.scopeEnded))
        }
    }
}
