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

/// The required and background declarations of a resident.
public struct StartupBody<Owner: Resident>: Sendable {
    let nodes: [Instruction]
}

/// The output type available to an ephemeral's readers.
public protocol StepList<Output>: Sendable {
    /// The value returned by the final step. In a protocol refining ``Ephemeral``,
    /// use `Body.Output` or default a custom associated type to it.
    associatedtype Output: Sendable
}

/// Finite declarations with zero or one typed suspension point.
public struct StepsBody<Owner: Cycle, Output: Sendable, each Answer: Sendable>: StepList {
    let nodes: [Instruction]
}

/// Independent child branches. Failure cancels unfinished siblings.
public struct Parallel<Owner: Cycle, Body: Sendable>: Sendable {
    let branches: [Instruction]
    /// Each declaration is a branch, including those in reusable steps and
    /// directly nested parallel groups. A background sequence keeps its own
    /// budget. The next step waits for all required branches.
    public init(@Builder<Owner, Body> _ content: () -> Builder<Owner, Body>.Block<Void>) {
        // Inner groups already flattened their children at construction.
        branches = content().nodes.reduce(into: []) { result, node in
            if case .parallel(let children) = node {
                result.append(contentsOf: children)
            } else {
                result.append(node)
            }
        }
    }
}

/// A resident-owned sequence. Budget expiry releases readiness and leaves the work running.
public struct Background<Owner: Resident>: Sendable {
    let node: Instruction
    /// Run the sequence with a shared readiness budget. Zero releases readiness
    /// immediately. Failure before release fails startup. A later failure ends
    /// this sequence and appears as a nonfatal step failure.
    public init(
        waitingUpTo budget: Duration = .zero,
        @Builder<Owner, StepsBody<Owner, Void>> _ content: () -> StepsBody<Owner, Void>
    ) {
        node = .background(max(.zero, budget), content().nodes)
    }
}

/// The final declaration in a resumable ephemeral. Build its continuation only
/// after an answer arrives. Restoration skips everything before this boundary.
public struct Awaiting<Owner: Cycle, Answer: Sendable, Output: Sendable>: Sendable {
    let node: Instruction
    /// Infer the answer from the second argument of the ephemeral's Steps type.
    /// Hajime builds the continuation once on the main actor when execution
    /// reaches this boundary with an accepted answer. Its steps retain their isolation.
    public init(
        @Builder<Owner, StepsBody<Owner, Output>>
        _ content: @escaping @MainActor @Sendable (Answer) -> StepsBody<Owner, Output>
    ) {
        node = .awaiting { content($0 as! Answer).nodes }
    }
}

/// An intermediate result for the owner's lifecycle declaration.
public typealias Block<Owner: Cycle, Output: Sendable> = Builder<Owner, Owner.Body>.Block<Output>

/// One result builder checks owner, output, background eligibility and suspension placement.
@resultBuilder public enum Builder<C: Cycle, Body: Sendable> {
    /// An intermediate result bound to this builder's owner and declaration context.
    public struct Block<Output: Sendable>: Sendable {
        let nodes: [Instruction]
    }

    public static func buildExpression<T>(_ step: Step<Execution<C>, T>) -> Block<T> {
        Block(nodes: [.step(Operation(step) { $0 as! Execution<C> })])
    }

    // Resident steps can discard a spawn both inline and in helpers. An
    // ephemeral can return the child handle as its value, so preserve it there.
    public static func buildExpression<D: Cycle>(_ step: Step<Execution<C>, Execution<D>>) -> Block<Void>
    where C: Resident {
        Block(nodes: [.step(Operation(step) { $0 as! Execution<C> })])
    }

    public static func buildExpression<T>(_ step: Step<Void, T>) -> Block<T> {
        Block(nodes: [.step(Operation(step) { _ in () })])
    }

    /// Insert the owner's steps inline. The empty answer pack excludes suspension points.
    public static func buildExpression<T>(_ steps: StepsBody<C, T>) -> Block<T> {
        Block(nodes: steps.nodes)
    }

    public static func buildExpression(_ group: Parallel<C, Body>) -> Block<Void> {
        Block(nodes: [.parallel(group.branches)])
    }

    public static func buildExpression(_ group: Background<C>) -> Block<Void>
    where C: Resident, Body == StartupBody<C> {
        Block(nodes: [group.node])
    }

    public static func buildExpression<A, T>(_ wait: Awaiting<C, A, T>) -> Awaiting<C, A, T>
    where Body == StepsBody<C, T, A> { wait }

    public static func buildBlock() -> Block<Void> { Block(nodes: []) }
    public static func buildPartialBlock<T>(first: Block<T>) -> Block<T> { first }
    public static func buildPartialBlock<T>(accumulated: Block<Void>, next: Block<T>) -> Block<T> {
        Block(nodes: accumulated.nodes + next.nodes)
    }
    public static func buildPartialBlock<A, T>(first: Awaiting<C, A, T>) -> StepsBody<C, T, A> {
        StepsBody(nodes: [first.node])
    }
    public static func buildPartialBlock<A, T>(
        accumulated: Block<Void>, next: Awaiting<C, A, T>
    ) -> StepsBody<C, T, A> {
        StepsBody(nodes: accumulated.nodes + [next.node])
    }
    public static func buildOptional(_ block: Block<Void>?) -> Block<Void> {
        block ?? buildBlock()
    }
    public static func buildEither<T>(first: Block<T>) -> Block<T> { first }
    public static func buildEither<T>(second: Block<T>) -> Block<T> { second }
    public static func buildArray(_ blocks: [Block<Void>]) -> Block<Void> {
        Block(nodes: blocks.flatMap(\.nodes))
    }
    public static func buildFinalResult(_ body: Block<Void>) -> Block<Void> { body }
    public static func buildFinalResult(_ body: Block<Void>) -> StartupBody<C>
    where C: Resident, Body == StartupBody<C> {
        StartupBody(nodes: body.nodes)
    }
    public static func buildFinalResult<T>(_ body: Block<T>) -> StepsBody<C, T> where Body: StepList {
        StepsBody(nodes: body.nodes)
    }
    public static func buildFinalResult<A, T>(_ body: StepsBody<C, T, A>) -> StepsBody<C, T, A> { body }
}
