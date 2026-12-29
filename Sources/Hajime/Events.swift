import Foundation
import os

/// Decide synchronously. Optional work belongs to the handler's execution.
public struct EventResponse<C: Cycle>: Sendable {
    let passes: Bool
    let work: (@Sendable (Hajime<C>) async throws -> Void)?

    public static var pass: Self { Self(passes: true, work: nil) }
    public static var handled: Self { Self(passes: false, work: nil) }
    public static func pass(_ body: @escaping @isolated(any) @Sendable (Hajime<C>) async throws -> Void) -> Self {
        Self(passes: true) { try await body($0) }
    }
    public static func handled(_ body: @escaping @isolated(any) @Sendable (Hajime<C>) async throws -> Void) -> Self {
        Self(passes: false) { try await body($0) }
    }
}

/// A chain of exact-type event handlers. Register each type once per definition.
public struct EventHandlers<C: Cycle>: Sendable {
    var entries: [ObjectIdentifier: @MainActor @Sendable (any Sendable) -> EventResponse<C>] = [:]

    public static func on<E: Sendable>(
        _ type: E.Type, _ handler: @escaping @MainActor @Sendable (E) -> EventResponse<C>
    ) -> Self { Self().on(type, handler) }

    public func on<E: Sendable>(
        _ type: E.Type, _ handler: @escaping @MainActor @Sendable (E) -> EventResponse<C>
    ) -> Self {
        var copy = self
        let key = ObjectIdentifier(type)
        precondition(entries[key] == nil, "Duplicate event registration")
        copy.entries[key] = { handler($0 as! E) }
        return copy
    }
}

extension Hajime {
    /// Active ephemerals can intercept immediately. Initializing residents defer
    /// ordinary admission until startup has established their initial subtree.
    public func send<E: Sendable>(_ event: E) {
        node.admit(event)
    }

    func configure() {
        node.requests = definition.requests.entries.mapValues { handler in
            { [self] pending in try await handler(self, pending) }
        }
        node.events = definition.events.entries.mapValues { handler in
            { [self] event, rest in
                let response = handler(event)
                guard let work = response.work else { return response.passes }
                node.launch {
                    do { try await ExecutionOwner(self.node.id).run { try await work(self) } }
                    catch {
                        if !CancellationReason.isCancellation(error) {
                            Logger(subsystem: "eu.lelfe.hajime", category: "events")
                                .error("Event work failed: \(String(reflecting: type(of: error)), privacy: .public)")
                        }
                    }
                    if response.passes && !self.node.closed { rest() }
                }
                return false
            }
        }
    }
}

@MainActor struct Recipient {
    weak var node: CycleNode?
}

@MainActor struct Route {
    let event: any Sendable
    let type: ObjectIdentifier
    var remaining: ArraySlice<Recipient>
    var deferred: Set<UUID>?

    func deliver() {
        var tail = remaining
        while let recipient = tail.popFirst() {
            guard let node = recipient.node, !node.closed else { continue }
            if case .initializing = node.phase {
                var waiting = self
                waiting.remaining = [recipient] + tail
                node.inbox.append(waiting)
                return
            }
            var next = self
            next.remaining = tail
            if node.events[type]?(event, { [next] in next.deliver() }) == false { return }
        }
        if let deferred, let receiver = admission?.node, !receiver.closed {
            receiver.admitOrdinary(event, type: type, excluding: deferred)
        }
    }

    var admission: Recipient?
}

extension CycleNode {
    typealias EventHandler = @MainActor (any Sendable, @escaping @MainActor () -> Void) -> Bool

    private func snapshot(_ type: ObjectIdentifier, excluding: Set<UUID> = []) -> [Recipient] {
        var result: [Recipient] = []
        func visit(_ node: CycleNode) {
            guard !node.closed else { return }
            for child in node.children.reversed() { visit(child.node) }
            if node.events[type] != nil && !excluding.contains(node.id) {
                result.append(Recipient(node: node))
            }
        }
        visit(self)
        return result
    }

    func admit(_ event: any Sendable) {
        guard !closed else { return }
        incoming.append(event)
        guard !routing else { return }
        routing = true
        defer { routing = false; incoming.removeAll() }
        var index = 0
        while index < incoming.count && !closed {
            let input = incoming[index]
            index += 1
            let type = ObjectIdentifier(Swift.type(of: input))
            if case .initializing = phase {
                let early = snapshot(type).filter { $0.node?.resident == false }
                Route(event: input, type: type, remaining: early[...],
                      deferred: Set(early.compactMap { $0.node?.id }), admission: Recipient(node: self)).deliver()
            } else {
                admitOrdinary(input, type: type, excluding: [])
            }
        }
    }

    func admitOrdinary(_ event: any Sendable, type: ObjectIdentifier, excluding: Set<UUID>) {
        var route = Route(event: event, type: type, remaining: [])
        if case .initializing = phase {
            route.deferred = excluding
            inbox.append(route)
            return
        }
        let candidates = snapshot(type, excluding: excluding)
        // A ready branch must not block an active interceptor behind an unready resident.
        let ordered = candidates.filter { $0.node?.resident == false } + candidates.filter { $0.node?.resident == true }
        route.remaining = ordered[...]
        route.deliver()
    }

    func drainInbox() {
        guard !draining else { return }
        draining = true
        let wasRouting = routing
        routing = true
        let queued = inbox
        inbox.removeAll()
        for route in queued {
            if let excluded = route.deferred {
                if !closed { admitOrdinary(route.event, type: route.type, excluding: excluded) }
            } else { route.deliver() }
        }
        routing = wasRouting
        draining = false
        if !routing, !incoming.isEmpty {
            let last = incoming.removeLast()
            admit(last)
        }
    }
}
