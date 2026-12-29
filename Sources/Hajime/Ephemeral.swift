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

/// One answer per execution, including answers delivered before the first step.
/// All access is serialized with replacement and teardown.
@MainActor final class Suspension {
    private(set) var accepted = false
    private var early: (any Sendable)?
    private var reader: CheckedContinuation<any Sendable, any Error>?

    func offer(_ answer: any Sendable) -> Bool {
        guard !accepted else { return false }
        accepted = true
        if let reader {
            self.reader = nil
            reader.resume(returning: answer)
        } else {
            early = answer
        }
        return true
    }

    func wait() async throws -> any Sendable {
        if let early {
            self.early = nil
            return early
        }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }

    func cancel() {
        reader?.resume(throwing: CancellationError())
        reader = nil
        early = nil
    }
}

extension Execution where Definition: Ephemeral {
    /// Offer an answer to exactly this execution, even before it reaches `Awaiting`.
    ///
    /// Hajime atomically accepts at most one answer and buffers an early answer.
    /// Call this directly for each matching callback. Duplicate rejection needs
    /// no separate flag. Earlier work must still succeed. Await `value` to
    /// observe the result.
    ///
    /// An answer representing cancellation is still a value for ``Awaiting``.
    /// Use ``stop()`` to cancel the execution. Coordinate any SDK work started
    /// outside the execution separately.
    ///
    /// - Returns: `true` if this call reserved the answer. Duplicate or competing
    ///   calls after acceptance, and calls during or after teardown, return `false`.
    @discardableResult
    public func resume<T, A: Sendable>(with answer: A) -> Bool
    where Definition.Body == StepsBody<Definition, T, A> {
        !node.closed && node.suspension.offer(answer)
    }
}

extension Execution {
    /// Continue a direct child or restore it at its suspension point.
    ///
    /// A matching child keeps its original definition and accepts at most one
    /// answer, including early answers. After teardown, a missing child can be
    /// restored again. Validate and claim the transaction in app storage first.
    ///
    /// - Returns: The execution that accepted the answer, or `nil` for a duplicate,
    ///   a stopping child or a closed parent.
    @discardableResult
    public func resume<C: Ephemeral & Swappable, T, A: Sendable>(
        _ definition: C, with answer: A
    ) -> Execution<C>? where C.Body == StepsBody<C, T, A> {
        guard !node.closed else { return nil }
        let key = Key(C.self, definition.id)
        if let current = node.children.last(where: { $0.node.key == key }) {
            guard let handle = current.handle as? Execution<C>, handle.resume(with: answer) else { return nil }
            return handle
        }
        let child = register(definition, resident: false, map: Execution<C>.mapState, answer: answer)
        guard !child.node.closed else { return nil }
        child.node.start(definition.steps.nodes, owner: child, restoring: true)
        return child
    }
}
