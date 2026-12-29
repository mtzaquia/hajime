/// One named operation. A closure taking an owner receives the enclosing execution.
public struct Step<Context: Sendable, Output: Sendable>: Sendable {
    let name: String
    let priority: TaskPriority
    let operation: @isolated(any) @Sendable (Context) async throws -> Output
    var conditions: [@Sendable () async -> Bool] = []

    public init<C: Cycle>(
        _ name: String, priority: TaskPriority = .userInitiated,
        _ operation: @escaping @isolated(any) @Sendable (Context) async throws -> Output
    ) where Context == Hajime<C> {
        self.name = name
        self.priority = priority
        self.operation = operation
    }

    public init(
        _ name: String, priority: TaskPriority = .userInitiated,
        _ operation: @escaping @isolated(any) @Sendable () async throws -> Output
    ) where Context == Void {
        self.name = name
        self.priority = priority
        self.operation = { _ in try await operation() }
    }

    /// Evaluate at execution time. A required result can never be skipped.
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

    init<C,T>(_ step: Step<C,T>, bind: @escaping @Sendable (any Sendable) -> C) {
        name = step.name
        priority = step.priority
        conditions = step.conditions
        run = { try await step.operation(bind($0)) }
    }
}

enum Instruction: Sendable {
    case step(Operation)
    case parallel([[Instruction]])
    case background(Duration, [Instruction])
    case awaiting(@Sendable (any Sendable) -> [Instruction])
}
