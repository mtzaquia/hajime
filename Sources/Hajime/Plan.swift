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

/// A reusable sequence that accepts steps with different failure types.
public typealias Plan = Failable<any Error>.Plan

// Copies of an unnamed plan can share work without matching every
// other plan that happens to use the default diagnostic label.
enum PlanIdentity: Hashable, Sendable {
    case named(String)
    case anonymous(UUID)
}

extension Failable {
    /// A reusable sequence of asynchronous operations.
    ///
    /// Each call to ``run(instrumentation:)`` owns a separate execution and
    /// awaits all its work. Embed the sequence in a ``Bootstrap`` to include
    /// it in shared initialization.
    public struct Plan: Sendable {
        let identity: PlanIdentity
        fileprivate let nodes: [PlanNode]
        private var conditions = Conditions()

        /// The public timing label, defaulting to `"plan"` for unnamed plans.
        public var name: String {
            switch identity {
            case .named(let name): name
            case .anonymous: "plan"
            }
        }

        /// Builds the declarations once. Use ``when(_:)`` for per-run decisions.
        ///
        /// - Parameters:
        ///   - name: A stable name without user data for timing and scope matching.
        ///     Omit it to match only copies of this plan within a scope.
        ///   - content: The declarations to execute on each run.
        public init(_ name: String? = nil, @PlanBuilder<Plan, Failure> _ content: () -> PlanBuilder<Plan, Failure>) {
            self.init(name, built: content())
        }

        init(_ name: String?, built: PlanBuilder<Plan, Failure>) {
            identity = name.map(PlanIdentity.named) ?? .anonymous(UUID())
            nodes = built.nodes
        }

        /// Returns a plan that checks the condition each time execution reaches it.
        ///
        /// Conditions run in declaration order. The first false result skips
        /// the remaining checks and every nested step. A ``Bootstrap`` reports
        /// ``BootProgress/Phase/skipped`` for each of those steps.
        public func when(
            _ condition: @isolated(any) @escaping @Sendable () async -> Bool
        ) -> Plan {
            var copy = self
            copy.conditions.append { await condition() }
            return copy
        }

        /// Runs every required operation in the calling task's lifetime.
        ///
        /// All started work returns before this call finishes. An error in
        /// ``Parallel`` requests cancellation of its unfinished siblings.
        ///
        /// - Parameter instrumentation: The timing configuration for this run.
        /// - Throws: An ``ExecutionError`` carrying the first failure, cancellation
        ///   reason or dependency cycle. Cancelling the caller stops this run.
        public func run(instrumentation: BootInstrumentation = .automatic) async throws(ExecutionError<Failure>) {
            if Task.isCancelled { throw .cancelled(.reader) }
            let timing = BootRunInstrumentation(
                bootstrap: name, attempt: 1, configuration: instrumentation,
                root: .plan, stepNames: node.stepNames
            )
            do {
                try await HajimeLogTrace.withNewID(timing.traceID) {
                    try await node.execute(context: BootExecutionContext(instrumentation: timing))
                    try Task.checkCancellation()
                }
                timing.finish(.success(()))
            } catch {
                let failure: ExecutionError<Failure> = Task.isCancelled ? .cancelled(.reader) : .init(catching: error)
                timing.finish(.failure(failure.diagnosticError))
                throw failure
            }
        }

        fileprivate var node: PlanNode { .sequence(nodes, conditions) }
    }
}

struct Conditions: Sendable {
    private var checks: [@Sendable () async -> Bool] = []

    mutating func append(_ check: @escaping @Sendable () async -> Bool) {
        checks.append(check)
    }

    func evaluate() async throws -> Bool {
        for check in checks {
            try Task.checkCancellation()
            let matches = await ExecutionOwner.scoped(check)
            try Task.checkCancellation()
            if !matches { return false }
        }
        return true
    }
}

/// A group of sibling declarations that can run concurrently.
///
/// An embedded ``Plan`` preserves its own sequence. The group waits for
/// every branch to finish or release readiness before continuing.
public struct Parallel<Context, Failure: Error>: Sendable {
    fileprivate let nodes: [PlanNode]

    /// Builds the children using the enclosing plan or bootstrap context.
    public init(@PlanBuilder<Context, Failure> _ content: () -> PlanBuilder<Context, Failure>) {
        nodes = content().nodes
    }
}

/// Work owned by a ``Bootstrap`` that can continue after readiness.
public struct Background: Sendable {
    fileprivate let node: PlanNode
    fileprivate let budget: Duration

    /// Gives the entire enclosed sequence one shared readiness budget.
    ///
    /// A zero or negative budget releases immediately. Expiry lets the
    /// sequence continue without cancelling or restarting the work.
    /// A failure before release fails boot.
    /// After release the same work continues and errors appear in
    /// ``Bootstrap/nonFatalFailures``. Cancellation still joins the work.
    public init(
        waitingUpTo budget: Duration = .zero,
        @PlanBuilder<Plan, any Error> _ content: () -> PlanBuilder<Plan, any Error>
    ) {
        self.budget = max(.zero, budget)
        node = .sequence(content().nodes)
    }
}

/// Builds sequences, branches, loops and concurrent groups.
///
/// Swift infers the context from the enclosing declaration. Only
/// ``Bootstrap`` and its parallel branches accept ``Background``.
@resultBuilder
public struct PlanBuilder<Context, Failure: Error>: Sendable {
    let nodes: [PlanNode]

    /// Combines declarations in source order.
    public static func buildBlock(_ components: Self...) -> Self {
        buildArray(components)
    }

    /// Includes an operation with the plan's failure type.
    public static func buildExpression(_ expression: Step<Failure>) -> Self {
        Self(nodes: [.step(expression.erased)])
    }

    // Give each Never overload a defaulted parameter so the exact match
    // wins when the enclosing plan also declares Never.
    /// Allows a nonthrowing step in any plan.
    public static func buildExpression(_ expression: Step<Never>, _: Void = ()) -> Self {
        Self(nodes: [.step(expression.erased)])
    }

    /// Accepts steps with different failure types in heterogeneous work.
    public static func buildExpression<E>(_ expression: Step<E>) -> Self where Failure == any Error {
        Self(nodes: [.step(expression.erased)])
    }

    /// Waits on a shared event without taking ownership of it.
    public static func buildExpression(_ expression: Failable<Failure>.Resumable<Void>) -> Self {
        event(expression)
    }

    /// Includes an event with no application failure.
    public static func buildExpression(_ expression: Failable<Never>.Resumable<Void>, _: Void = ()) -> Self {
        event(expression)
    }

    /// Waits for any event in heterogeneous work.
    public static func buildExpression<E>(_ expression: Failable<E>.Resumable<Void>) -> Self where Failure == any Error {
        event(expression)
    }

    private static func event<E>(_ expression: Failable<E>.Resumable<Void>) -> Self {
        Self(nodes: [.step(Step<any Error>(expression.name) { try await expression.value })])
    }

    /// Includes a concurrent group as one declaration.
    public static func buildExpression(_ expression: Parallel<Context, Failure>) -> Self {
        Self(nodes: [.parallel(expression.nodes)])
    }

    /// Preserves a nested sequence and its conditions as a single branch.
    public static func buildExpression(_ expression: Failable<Failure>.Plan) -> Self {
        Self(nodes: [expression.node])
    }

    /// Includes a nested plan with no application failure.
    public static func buildExpression(_ expression: Failable<Never>.Plan, _: Void = ()) -> Self {
        Self(nodes: [expression.node])
    }

    /// Accepts any nested plan in heterogeneous work.
    public static func buildExpression<E>(_ expression: Failable<E>.Plan) -> Self where Failure == any Error {
        Self(nodes: [expression.node])
    }

    /// Includes a group that may outlive bootstrap readiness.
    public static func buildExpression(_ expression: Background) -> Self where Context == Bootstrap {
        Self(nodes: [.background(expression.node, expression.budget)])
    }

    @available(*, unavailable, message: "Background belongs directly in Bootstrap or its parallel branches")
    public static func buildExpression(_ expression: Background) -> Self where Context == Failable<Failure>.Plan {
        fatalError("Unavailable")
    }

    /// Omits the declarations of an unselected conditional branch.
    public static func buildOptional(_ component: Self?) -> Self {
        component ?? Self(nodes: [])
    }

    /// Includes the first branch selected at construction.
    public static func buildEither(first component: Self) -> Self { component }
    /// Includes the second branch selected at construction.
    public static func buildEither(second component: Self) -> Self { component }

    /// Collects loop iterations in order when constructing the plan.
    public static func buildArray(_ components: [Self]) -> Self {
        Self(nodes: components.flatMap(\.nodes))
    }

    /// Includes declarations protected by an availability check.
    public static func buildLimitedAvailability(_ component: Self) -> Self { component }
}

indirect enum PlanNode: Sendable {
    case step(Step<any Error>)
    case sequence([PlanNode], Conditions = Conditions())
    case parallel([PlanNode])
    case background(PlanNode, Duration)

    func execute(context: BootExecutionContext) async throws {
        try Task.checkCancellation()
        switch self {
        case .step(let step):
            try await context.execute(step)
        case .sequence(let nodes, let conditions):
            guard try await conditions.evaluate() else {
                forEachStep { context.skip($0) }
                return
            }
            for node in nodes {
                try await node.execute(context: context)
            }
        case .background(let node, let budget):
            try await context.executeBackground(node, budget: budget)
        case .parallel(let nodes):
            try await context.instrumentation.measure(.parallel) {
                hajimeLog.hajimeDebug(
                    .parallelStarted(childCount: nodes.count)
                )

                do {
                    try await executeConcurrently(nodes) { node in
                        try await node.execute(context: context)
                    }
                    hajimeLog.hajimeDebug(
                        .parallelSucceeded(childCount: nodes.count)
                    )
                } catch where error.isHajimeCancellation {
                    hajimeLog.hajimeDebug(
                        .parallelCancelled(childCount: nodes.count)
                    )
                    throw error
                } catch {
                    hajimeLog.hajimeDebug(
                        .parallelFailed(
                            childCount: nodes.count,
                            error: error
                        )
                    )
                    throw error
                }
            }
        }
    }
}

extension PlanNode {
    var stepNames: [String] {
        var names: [String] = []
        forEachStep { names.append($0.name) }
        return names
    }
}

private func executeConcurrently<Element: Sendable>(
    _ elements: [Element],
    operation: @escaping @Sendable (Element) async throws -> Void
) async throws {
    if elements.count == 1, let element = elements.first {
        try await operation(element)
        return
    }
    try await withThrowingTaskGroup(of: Void.self) { group in
        for element in elements {
            group.addTask {
                try await operation(element)
            }
        }

        while let _ = try await group.next() {}
        try Task.checkCancellation()
    }
}

extension PlanNode {
    func preparedForBootstrap(names: inout [String]) -> PlanNode {
        switch self {
        case .step(var step):
            names.append(step.name)
            step.progressID = BootProgress.ID()
            return .step(step)
        case .sequence(let nodes, let conditions):
            let children = nodes.map { $0.preparedForBootstrap(names: &names) }
            return .sequence(children, conditions)
        case .background(let node, let budget):
            return .background(node.preparedForBootstrap(names: &names), budget)
        case .parallel(let nodes):
            return .parallel(nodes.map { $0.preparedForBootstrap(names: &names) })
        }
    }

    func forEachStep(_ visit: (Step<any Error>) -> Void) {
        switch self {
        case .step(let step): visit(step)
        case .background(let node, _): node.forEachStep(visit)
        case .sequence(let nodes, _), .parallel(let nodes):
            nodes.forEach { $0.forEachStep(visit) }
        }
    }
}
