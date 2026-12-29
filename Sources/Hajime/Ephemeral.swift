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
        } else { early = answer }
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

extension Hajime where Definition: Ephemeral {
    /// Offer an answer to exactly this execution. Earlier work must still succeed.
    @discardableResult
    public func resume<T, A: Sendable>(with answer: A) -> Bool
    where Definition.Body == StepsBody<Definition,T,A> {
        !node.closed && node.suspension.offer(answer)
    }
}

extension Hajime {
    /// Continue a direct child or restore it at its suspension point.
    ///
    /// The current definition wins on a live match. Returns nil for a duplicate,
    /// a stopping child or a closed parent. After teardown, a missing child is
    /// restorable again. Validate and claim the transaction in app storage first.
    @discardableResult
    public func resume<C: Ephemeral & Swappable, T, A: Sendable>(
        _ definition: C, with answer: A
    ) -> Hajime<C>? where C.Body == StepsBody<C,T,A> {
        guard !node.closed else { return nil }
        let key = Key(C.self, definition.id)
        if let current = node.children.last(where: { $0.node.key == key }) {
            guard let handle = current.handle as? Hajime<C>, handle.resume(with: answer) else { return nil }
            return handle
        }
        let child = register(definition, resident: false, map: Hajime<C>.mapState, answer: answer)
        guard !child.node.closed else { return nil }
        child.node.start(definition.steps.nodes, owner: child, restoring: true)
        return child
    }
}
