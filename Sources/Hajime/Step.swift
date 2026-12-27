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

/// A named operation whose failure is inferred from its closure or function reference.
public typealias Step<Failure: Error> = Failable<Failure>.Step

extension Failable {
    /// One named asynchronous operation in a ``Plan`` or ``Bootstrap``.
    ///
    /// A step runs when execution reaches its declaration. Steps declared next to
    /// each other run sequentially unless they are nested in ``Parallel``.
    public struct Step: Sendable {
        let name: String
        let priority: TaskPriority
        let operation: @isolated(any) @Sendable () async throws(Failure) -> Void
        // Only a bootstrap assigns a distinct identity to each occurrence.
        var progressID = BootProgress.ID.unassigned
        private var conditions = Conditions()

        /// Creates a named step from an asynchronous operation.
        ///
        /// The operation may inherit actor isolation from its declaration. Throwing
        /// an error stops the surrounding sequence by default. Inside ``Parallel``,
        /// the error also requests cancellation of unfinished sibling operations.
        ///
        /// - Parameters:
        ///   - name: A stable diagnostic name that contains no sensitive values.
        ///   - priority: The requested operation priority. Defaults to `.userInitiated`.
        ///   - operation: The work to perform when execution reaches the step.
        public init(
            _ name: String,
            priority: TaskPriority = .userInitiated,
            _ operation: @isolated(any) @escaping @Sendable () async throws(Failure) -> Void
        ) {
            self.name = name
            self.priority = priority
            self.operation = operation
        }

        /// Returns a step that checks the condition each time execution reaches it.
        ///
        /// Conditions run in declaration order until one returns false.
        /// A false result skips the operation and all remaining checks.
        /// A bootstrap reports only ``BootProgress/Phase/skipped`` for this step.
        public func when(
            _ condition: @isolated(any) @escaping @Sendable () async -> Bool
        ) -> Step {
            var copy = self
            copy.conditions.append { await condition() }
            return copy
        }

        var erased: Failable<any Error>.Step {
            var step = Failable<any Error>.Step(name, priority: priority, operation)
            step.conditions = conditions
            return step
        }

        func shouldRun() async throws -> Bool {
            try await conditions.evaluate()
        }
    }
}
