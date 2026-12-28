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

extension Hajime {
    /// A child with a shared, typed result that remains readable after teardown.
    ///
    /// All `finish` forms return `true` only for the first accepted answer.
    /// Direct calls and event handlers compete for the same reservation. Read
    /// ``value`` for the final outcome after startup, completion and cleanup.
    public final class Ephemeral<Output: Sendable>: Cycle {
        /// A declaration used to match a child by name and output type.
        public struct Kind: Sendable {
            let name: String

            /// Defaults to a void callback when no result type can be inferred.
            // Prefer the generic factory so a value-producing finish closure
            // determines Output before Swift considers discarding its result.
            @_disfavoredOverload
            public static func ephemeral(_ name: String) -> Self where Output == Void {
                Self(name: name)
            }

            /// Declare the result type here if the handler returns `.pass` before its first `.finish`.
            public static func ephemeral(_ name: String, _ output: Output.Type = Output.self) -> Self {
                Self(name: name)
            }
        }

        private let result: SharedResult<Output>

        // The synthesized generic deinitializer triggers swiftlang/swift#90385.
        @_optimize(none)
        isolated deinit {}

        init(_ node: CycleNode) {
            let result = SharedResult<Output>()
            self.result = result
            super.init(node)
            node.publish = { error in
                if let error { result.resolve(.failure(error)) }
            }
        }

        /// Await the original outcome. Cancelling this task removes only this reader.
        /// A member cannot wait for its own enclosing lifetime to finish.
        public var value: Output {
            get async throws {
                if node.containsCaller { throw DependencyCycle() }
                return try await result.value
            }
        }

        /// Whether this handle can still accept an answer. Safe to read on any executor.
        /// When callbacks race, use the return value of `finish` to identify the winner.
        public nonisolated var isPending: Bool { node.status.state.acceptsCompletion }

        /// Reserves a successful completion for a child with no output.
        @discardableResult
        public nonisolated func finish() -> Bool where Output == Void {
            finish {}
        }

        /// Forwards an SDK result with a concrete failure type.
        @discardableResult
        public nonisolated func finish<Failure: Error>(with result: Result<Output, Failure>) -> Bool {
            finish { try result.get() }
        }

        /// Accepts an existing result, including an inline `.success` or `.failure`.
        @discardableResult
        public nonisolated func finish(with result: Result<Output, any Error>) -> Bool {
            finish { try result.get() }
        }

        /// Reserves completion synchronously from any executor. Returns false for a
        /// duplicate or a closed child. Only the accepted operation can run.
        ///
        /// The child runs the operation after startup succeeds, owns its cancellation
        /// and joins cleanup before publishing ``value``. Acceptance does not guarantee
        /// success. Startup failure, replacement or stop can still end this attempt.
        @discardableResult
        public nonisolated func finish(
            _ action: @isolated(any) @escaping @Sendable () async throws -> Output
        ) -> Bool {
            guard node.status.reserve() else { return false }
            Task { @MainActor in complete(action) }
            return true
        }

        private func complete(_ action: @isolated(any) @escaping @Sendable () async throws -> Output) {
            let node = self.node
            guard !node.stopped else { return }
            node.status.report(.finishing)
            node.perform { [result] in
                do {
                    try await node.waitUntilReady()
                    try Task.checkCancellation()
                    let output = try await action()
                    guard !node.stopped else { return }
                    node.publish = { _ in result.resolve(.success(output)) }
                    node.close(nil)
                } catch {
                    node.close(error)
                }
            }
        }
    }
}

extension Hajime.Ephemeral where Output == Void {
    /// A step that waits for this specific request to finish on every run.
    /// Cancelling the step leaves the request active.
    public nonisolated var wait: Step {
        Step(name) { try await self.value }
    }
}
