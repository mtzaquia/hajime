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
import Observation

/// Starts resident lifecycles and configures process-wide diagnostics.
public enum Hajime {
    /// Register a root and begin startup on the main actor.
    ///
    /// Keep the returned execution alive. Registration returns before startup
    /// completes. Call `ready()` to wait for required work.
    @MainActor public static func start<Definition: Resident>(
        _ definition: Definition, instrumentation: Instrumentation = .automatic
    ) -> Execution<Definition> {
        let node = CycleNode(definition, resident: true, instrumentation: instrumentation)
        // Work uses a non-owning facade so an indefinitely suspended step
        // cannot keep the external root token alive.
        let updates = Updates<ResidentState>()
        let map = Execution<Definition>.mapState
        let root = Execution(definition, node: node, root: true, updates: updates, map: map)
        let owner = Execution(definition, node: node, updates: updates, map: map)
        owner.configure()
        node.start(definition.steps.nodes, owner: owner)
        return root
    }
}

/// A stored callback execution. Retain the reply until the SDK answers.
public typealias Reply<Answer: Sendable> = Execution<Result<Answer, any Error>>

@MainActor protocol ExecutionStorage<Definition>: Sendable {
    associatedtype Definition: Sendable
    var outcome: Outcome? { get }
    var isTerminal: Bool { get }
    func stop() async
    func release()
}

@MainActor private final class CycleStorage<C: Cycle>: ExecutionStorage {
    typealias Definition = C
    nonisolated let definition: C
    nonisolated let node: CycleNode
    let root: Bool
    let updates: Updates<C.State>
    let map: (Phase) -> C.State

    init(_ definition: C, node: CycleNode, root: Bool, updates: Updates<C.State>, map: @escaping (Phase) -> C.State) {
        self.definition = definition
        self.node = node
        self.root = root
        self.updates = updates
        self.map = map
        node.publishState = { phase in
            updates.send(map(phase))
            if phase.isTerminal { updates.finish() }
        }
    }

    var outcome: Outcome? { node.observedPhase.outcome }
    var isTerminal: Bool { node.observedPhase.isTerminal }

    func stop() async {
        let member = node.containsCaller
        node.close(.cancelled(.explicit))
        if !member { await node.teardown?.value }
    }

    func release() {
        if root { node.close(.cancelled(.explicit)) }
    }
}

/// A running cycle or a single reply. Keep the root alive until shutdown.
@MainActor public final class Execution<Definition: Sendable>: Observable {
    private nonisolated let storage: any ExecutionStorage<Definition>

    init(
        _ definition: Definition, node: CycleNode, root: Bool = false,
        updates: Updates<Definition.State> = Updates(), map: @escaping (Phase) -> Definition.State
    ) where Definition: Cycle {
        storage = CycleStorage(definition, node: node, root: root, updates: updates, map: map)
    }

    nonisolated init<Answer>(_ reply: Interaction<Answer>) where Definition == Result<Answer, any Error> {
        storage = reply
    }

    // Only the two constrained initializers above can select a backing type.
    private nonisolated func reply<Answer>(for _: Answer.Type) -> Interaction<Answer>
    where Definition == Result<Answer, any Error> {
        storage as! Interaction<Answer>
    }

    // Swift 6.3 can crash optimizing the isolated generic deinitializer.
    @_optimize(none)
    isolated deinit { storage.release() }

    /// The final outcome, fixed when teardown begins and available through cleanup.
    /// An early answer is provisional until the handler returns successfully.
    public var outcome: Outcome? { storage.outcome }

    /// True only after work and cleanup have returned.
    public var isTerminal: Bool { storage.isTerminal }

    /// Cancel this subtree or reply. Wait for cleanup unless called from inside
    /// the work being stopped. A scheduled stop takes effect on the main actor.
    public func stop() async { await storage.stop() }

    /// Reserve an answer from any executor. Duplicate and withdrawn replies return false.
    @discardableResult
    public nonisolated func finish<Answer: Sendable>(with result: Result<Answer, any Error>) -> Bool
    where Definition == Result<Answer, any Error> {
        reply(for: Answer.self).answers.reserve(result)
    }

    /// Reserve success for a callback that returns no value.
    @discardableResult
    public nonisolated func finish() -> Bool where Definition == Result<Void, any Error> {
        finish(with: .success(()))
    }

    /// Register one cleanup during initiation. Cancellation may run it while the
    /// handler is still active. The caller waits for both to finish.
    public nonisolated func onStop<Answer: Sendable>(
        _ cleanup: @escaping @isolated(any) @Sendable (Outcome) async -> Void
    ) where Definition == Result<Answer, any Error> {
        reply(for: Answer.self).register { await cleanup($0) }
    }
}

extension Execution where Definition: Cycle {
    private nonisolated var cycle: CycleStorage<Definition> { storage as! CycleStorage<Definition> }
    nonisolated var node: CycleNode { cycle.node }

    /// The definition installed at registration. Its business identity must stay stable.
    public nonisolated var definition: Definition { cycle.definition }

    /// Timing identity shared with this execution's measurements.
    public nonisolated var info: ExecutionInfo { node.timing.info }
    /// The observable state of this individual execution.
    public var state: Definition.State { cycle.map(node.observedPhase) }
    /// The current state followed by every subsequent transition through teardown.
    public var stateUpdates: AsyncStream<Definition.State> { cycle.updates.stream(replaying: [state]) }

    /// Register a new child. A matching swappable predecessor is stopped and joined
    /// before the new work begins. Registration does not wait for readiness.
    @discardableResult
    public func spawn<C: Resident>(_ definition: C, instrumentation: Instrumentation? = nil) -> Execution<C> {
        let child = register(definition, resident: true, map: Execution<C>.mapState, instrumentation: instrumentation)
        if !child.node.closed { child.node.start(definition.steps.nodes, owner: child) }
        return child
    }

    /// Start finite work. Await the returned execution's value to observe completion.
    @discardableResult
    public func spawn<C: Ephemeral, T, each A>(
        _ definition: C, instrumentation: Instrumentation? = nil
    ) -> Execution<C>
    where C.Body == StepsBody<C, T, repeat each A> {
        spawnEphemeral(definition, instrumentation: instrumentation)
    }

    /// Restore a split ephemeral without running its preparation or supplying an answer.
    /// A matching swappable execution is reused, including during teardown. Once removed,
    /// restoring again creates a fresh execution. Restore only outstanding operations.
    @discardableResult
    public func spawn<C: Ephemeral, T, E>(
        _ definition: C, from position: StartPosition, instrumentation: Instrumentation? = nil
    ) -> Execution<C> where C.Body == StepsBody<C, T, E> {
        if !node.closed, let key = (definition as? any Swappable)?.key,
            let match = node.current(key)?.handle as? Execution<C> {
            return match
        }
        return spawnEphemeral(definition, from: position, instrumentation: instrumentation)
    }

    private func spawnEphemeral<C: Ephemeral, T, each E>(
        _ definition: C, from position: StartPosition? = nil, instrumentation: Instrumentation?
    ) -> Execution<C> where C.Body == StepsBody<C, T, repeat each E> {
        let steps = node.closed ? [] : definition.steps.nodes
        let child = register(
            definition, resident: false, map: Execution<C>.mapState, steps: steps, instrumentation: instrumentation)
        if !child.node.closed { child.node.start(steps, owner: child, from: position) }
        return child
    }

    private func register<C: Cycle>(
        _ definition: C, resident: Bool, map: @escaping (Phase) -> C.State, steps: [Instruction] = [],
        instrumentation: Instrumentation?
    ) -> Execution<C> {
        let child = CycleNode(definition, resident: resident, parent: node, instrumentation: instrumentation)
        let handle = Execution<C>(definition, node: child, map: map)
        if !node.closed {
            handle.configure()
            if case .awaiting(let interceptor) = steps.last { child.suspension = Suspension(interceptor: interceptor) }
        }
        node.install(child, handle: handle)
        return handle
    }

    /// The active direct child with this definition type, including initialization.
    public subscript<C: Swappable>(_ type: C.Type) -> Execution<C>? where C.ID == ByType {
        self[type, id: ByType()]
    }

    /// The active direct child matching this business identity.
    public subscript<C: Swappable>(_ type: C.Type, id id: C.ID) -> Execution<C>? {
        node.active(Key(type, id))?.handle as? Execution<C>
    }
}

extension Execution where Definition: Resident {
    /// True from successful startup until stopping begins, including ongoing background work.
    public var isReady: Bool { if case .ready = state { true } else { false } }
    static func mapState(_ phase: Phase) -> ResidentState {
        switch phase {
        case .ready: .ready
        case .stopping(let outcome): .stopping(outcome)
        case .ended(.failed(let failure)): .failed(failure)
        case .ended(.cancelled(let reason)): .cancelled(reason)
        default: .initializing
        }
    }
}

extension Execution where Definition: Ephemeral {
    static func mapState(_ phase: Phase) -> EphemeralState {
        switch phase {
        case .awaiting: .awaiting
        case .stopping(let outcome): .stopping(outcome)
        case .ended(.finished): .finished
        case .ended(.failed(let failure)): .failed(failure)
        case .ended(.cancelled(let reason)): .cancelled(reason)
        default: .running
        }
    }
}
