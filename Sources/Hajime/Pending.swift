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

extension Hajime {
    /// A shared outcome that can be read by multiple callers.
    ///
    /// A submitted plan finishes automatically. An ephemeral also accepts
    /// external completion. Pass `some Hajime.Pending<Output>` to code that
    /// only needs to await the result.
    public protocol Pending<Output>: Sendable {
        /// The successful result, or `Void` for work without a payload.
        associatedtype Output: Sendable

        /// The stable diagnostic label used by a wait step.
        var name: String { get }

        /// Reads the same success or failure on every access. Cancelling
        /// one reader ends its wait without cancelling the operation.
        var value: Output { get async throws }
    }
}

extension Hajime.Pending where Output == Void {
    /// A step that waits for this specific outcome on every run.
    /// The step uses the operation's name for progress and timing.
    public var wait: Step {
        Step(name) { try await self.value }
    }
}

// The owning cycle drives the work. Readers only subscribe to its final result.
@MainActor
final class SharedResult<Output: Sendable>: Hajime.Pending {
    nonisolated let name: String
    let id = UUID()
    private typealias Outcome = Result<Output, any Error>
    private var outcome: Outcome?
    private var readers: [UUID: CheckedContinuation<Outcome, Never>] = [:]

    init(_ name: String) { self.name = name }

    var value: Output {
        get async throws {
            if Task.isCancelled { throw CancellationReason.reader }
            if let outcome { return try outcome.get() }
            if ExecutionOwner.current?.id == .operation(id) { throw Hajime.DependencyCycle() }
            let reader = UUID()
            let result: Outcome = await withTaskCancellationHandler {
                await withCheckedContinuation { readers[reader] = $0 }
            } onCancel: {
                Task { @MainActor in
                    self.readers.removeValue(forKey: reader)?.resume(returning: .failure(CancellationReason.reader))
                }
            }
            if Task.isCancelled { throw CancellationReason.reader }
            return try result.get()
        }
    }

    func resolve(_ result: Result<Output, any Error>) {
        guard outcome == nil else { return }
        outcome = result
        for reader in readers.values { reader.resume(returning: result) }
        readers.removeAll()
    }
}
