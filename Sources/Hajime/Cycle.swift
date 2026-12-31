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
    /// Register an independent root and begin startup on the main actor.
    /// Starting another root of the same type leaves this tree running.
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

/// One execution of a definition. Keep the root alive until shutdown.
@MainActor public final class Execution<Definition: Cycle>: Observable {
    /// The definition supplied when this execution was registered.
    public nonisolated let definition: Definition
    let node: CycleNode
    /// Timing identity shared with this execution's measurements.
    public nonisolated var info: ExecutionInfo { node.timing.info }
    private let root: Bool
    private let updates: Updates<Definition.State>
    private let map: (Phase) -> Definition.State

    /// The observable state of this individual execution.
    public var state: Definition.State { map(node.observedPhase) }
    /// The current state followed by every subsequent transition through teardown.
    public var stateUpdates: AsyncStream<Definition.State> { updates.stream(replaying: [state]) }

    init(
        _ definition: Definition, node: CycleNode, root: Bool = false,
        updates: Updates<Definition.State> = Updates(), map: @escaping (Phase) -> Definition.State
    ) {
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

    // Swift 6.3 can crash optimizing the isolated generic deinitializer.
    @_optimize(none)
    isolated deinit {
        if root { node.close(.cancelled(.explicit)) }
    }

    /// Register a resident, replacing any direct child of the same type.
    ///
    /// Returns the new execution immediately. Its startup waits for
    /// predecessor cleanup. Call `ready()` on the handle to wait for startup.
    @discardableResult
    public func spawn<C: Resident>(_ definition: C, instrumentation: Instrumentation? = nil) -> Execution<C> {
        let child = register(definition, resident: true, map: Execution<C>.mapState, instrumentation: instrumentation)
        if !child.node.closed { child.node.start(definition.steps.nodes, owner: child) }
        return child
    }

    /// Register an ephemeral, replacing any direct child of the same type.
    ///
    /// The new matcher can receive events immediately. Work waits for predecessor cleanup.
    /// Await `value` for completion. Cancelling that wait leaves the child running.
    @discardableResult
    public func spawn<C: Ephemeral, T, each A>(
        _ definition: C, instrumentation: Instrumentation? = nil
    ) -> Execution<C>
    where C.Body == StepsBody<C, T, repeat each A> {
        spawnEphemeral(definition, instrumentation: instrumentation)
    }

    /// Register a fresh split ephemeral at its suspension point, skipping preparation.
    ///
    /// This replaces any direct child of the same type and starts without an
    /// answer. Keep the returned handle to send a callback to this attempt.
    @discardableResult
    public func spawn<C: Ephemeral, T, E>(
        _ definition: C, from position: StartPosition, instrumentation: Instrumentation? = nil
    ) -> Execution<C> where C.Body == StepsBody<C, T, E> {
        spawnEphemeral(definition, from: position, instrumentation: instrumentation)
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

    /// The active direct child of this type, including during startup.
    ///
    /// This observable lookup returns `nil` while the child is absent or stopping.
    /// Read it again to see a replacement. A captured handle always identifies
    /// the same attempt. Use `try await parent[ready: Child.self]` to wait for
    /// a ready resident.
    public subscript<C: Cycle>(current type: C.Type) -> Execution<C>? {
        node.active(ObjectIdentifier(type))?.handle as? Execution<C>
    }

    /// The final outcome, fixed when teardown begins and available through cleanup.
    ///
    /// An ephemeral can already have accepted an answer while this is still `nil`.
    public var outcome: Outcome? { node.observedPhase.outcome }
    /// True only after work and cleanup have returned. During teardown this
    /// remains `false` even though ``outcome`` is already available.
    public var isTerminal: Bool { node.observedPhase.isTerminal }

    /// Cancel this subtree and wait for cleanup unless the call would join itself.
    /// Calls from this subtree or a predecessor it must join request cancellation and return.
    ///
    /// A stop takes effect when this method runs on the main actor. Scheduling
    /// it in a new task leaves time for other code to run first.
    public func stop() async {
        let wouldJoinSelf = node.containsCaller || node.predecessorContainsCaller
        node.close(.cancelled(.explicit))
        if !wouldJoinSelf { await node.teardown?.value }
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
