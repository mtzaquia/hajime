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

/// One named operation. A closure taking an owner receives the enclosing execution.
public struct Step<Context: Sendable, Output: Sendable>: Sendable {
    let name: String
    let priority: TaskPriority
    let operation: @isolated(any) @Sendable (Context) async throws -> Output
    var conditions: [@Sendable () async -> Bool] = []

    /// Run a named operation with its owning execution. The priority applies to
    /// this step. Keep sensitive values out of the name, which appears in traces.
    public init<C: Cycle>(
        _ name: String, priority: TaskPriority = .userInitiated,
        _ operation: @escaping @isolated(any) @Sendable (Context) async throws -> Output
    ) where Context == Execution<C> {
        self.name = name
        self.priority = priority
        self.operation = operation
    }

    /// Run work that needs no execution parameter. Reuse the declaration in
    /// multiple lifecycles. Each occurrence receives its own progress identity.
    public init(
        _ name: String, priority: TaskPriority = .userInitiated,
        _ operation: @escaping @isolated(any) @Sendable () async throws -> Output
    ) where Context == Void {
        self.name = name
        self.priority = priority
        self.operation = { _ in try await operation() }
    }

    /// Evaluate the condition when execution reaches this step.
    ///
    /// Read mutable state inside the closure to see changes from earlier steps.
    /// A false condition reports `.skipped` and skips remaining conditions and
    /// the operation. Only steps that return `Void` support this modifier.
    public func when(
        _ condition: @escaping @isolated(any) @Sendable () async -> Bool
    ) -> Self where Output == Void {
        var copy = self
        copy.conditions.append { await condition() }
        return copy
    }
}

// Erase only at the interpreter boundary. The builder binds Context and the
// final output before a sequence can be installed on a matching execution.
struct Operation: Sendable {
    let name: String
    let priority: TaskPriority
    let conditions: [@Sendable () async -> Bool]
    let run: @Sendable (any Sendable) async throws -> any Sendable

    init<C, T>(_ step: Step<C, T>, bind: @escaping @Sendable (any Sendable) -> C) {
        name = step.name
        priority = step.priority
        conditions = step.conditions
        run = { try await step.operation(bind($0)) }
    }
}

enum Instruction: Sendable {
    case step(Operation)
    case parallel([Instruction])
    case background(Duration, [Instruction])
    case awaiting(@MainActor @Sendable (any Sendable) -> [Instruction])
}
