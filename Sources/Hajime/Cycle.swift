import Foundation
import Observation

/// One execution of a definition. Keep the root alive until shutdown.
@MainActor public final class Hajime<Definition: Cycle>: Observable {
    public nonisolated let definition: Definition
    let node: CycleNode
    public nonisolated var info: ExecutionInfo { node.timing.info }
    private let root: Bool
    private let updates: Updates<Definition.State>
    private let map: (Phase) -> Definition.State

    public var state: Definition.State { map(node.observedPhase) }
    /// The current state followed by every subsequent transition through teardown.
    public var stateUpdates: AsyncStream<Definition.State> { updates.stream(replaying: [state]) }

    init(_ definition: Definition, node: CycleNode, root: Bool = false, updates: Updates<Definition.State> = Updates(), map: @escaping (Phase) -> Definition.State) {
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

    /// Register a root immediately. Initialization can still be running when this returns.
    public static func start(_ definition: Definition, instrumentation: Instrumentation = .automatic) -> Hajime<Definition> where Definition: Resident {
        let node = CycleNode(definition, resident: true, instrumentation: instrumentation)
        // Work uses a non-owning facade so an indefinitely suspended step
        // cannot keep the external root token alive.
        let root = Hajime(definition, node: node, root: true, map: mapState)
        let owner = Hajime(definition, node: node, updates: root.updates, map: mapState)
        owner.configure()
        node.start(definition.steps.nodes, owner: owner)
        return root
    }

    /// Register a new child. A matching swappable predecessor is stopped and joined
    /// before the new work begins. Registration does not wait for readiness.
    @discardableResult
    public func spawn<C: Resident>(_ definition: C, instrumentation: Instrumentation? = nil) -> Hajime<C> {
        let child = register(definition, resident: true, map: Hajime<C>.mapState, instrumentation: instrumentation)
        if !child.node.closed { child.node.start(definition.steps.nodes, owner: child) }
        return child
    }

    /// Start finite work. Await the returned execution's value to observe completion.
    @discardableResult
    public func spawn<C: Ephemeral, T, each A>(_ definition: C, instrumentation: Instrumentation? = nil) -> Hajime<C>
    where C.Body == StepsBody<C,T,repeat each A> {
        let child = register(definition, resident: false, map: Hajime<C>.mapState, instrumentation: instrumentation)
        if !child.node.closed { child.node.start(definition.steps.nodes, owner: child) }
        return child
    }

    func register<C: Cycle>(_ definition: C, resident: Bool, map: @escaping (Phase) -> C.State, answer: (any Sendable)? = nil, instrumentation: Instrumentation? = nil) -> Hajime<C> {
        let child = CycleNode(definition, resident: resident, parent: node, instrumentation: instrumentation)
        let handle = Hajime<C>(definition, node: child, map: map)
        if let answer { _ = child.suspension.offer(answer) }
        if !node.closed { handle.configure() }
        node.install(child, handle: handle)
        return handle
    }

    /// The active direct child with this definition type, including initialization.
    public subscript<C: Swappable>(_ type: C.Type) -> Hajime<C>? where C.ID == ByType {
        self[type, id: ByType()]
    }

    /// The active direct child matching this business identity.
    public subscript<C: Swappable>(_ type: C.Type, id id: C.ID) -> Hajime<C>? {
        node.active(Key(type, id))?.handle as? Hajime<C>
    }

    /// Fixed when teardown begins.
    public var outcome: Outcome? { node.observedPhase.outcome }
    /// True only after work and cleanup have returned.
    public var isTerminal: Bool { node.observedPhase.isTerminal }

    /// Cancel this subtree and join it. From within the subtree, only request a stop.
    public func stop() async {
        let member = node.containsCaller
        node.close(.cancelled(.explicit))
        if !member { await node.teardown?.value }
    }
}

extension Hajime where Definition: Resident {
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

extension Hajime where Definition: Ephemeral {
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
