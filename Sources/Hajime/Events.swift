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
import os

/// Decide synchronously. Optional work belongs to the handler's execution.
public struct EventResponse<C: Cycle>: Sendable {
    let passes: Bool
    let work: (@Sendable (Execution<C>) async throws -> Void)?

    /// Continue synchronously along the current route.
    public static var pass: Self { Self(passes: true, work: nil) }
    /// Claim the event immediately.
    public static var handled: Self { Self(passes: false, work: nil) }
    /// Continue after the work returns, provided the owner survives.
    public static func pass(_ body: @escaping @isolated(any) @Sendable (Execution<C>) async throws -> Void) -> Self {
        Self(passes: true) { try await body($0) }
    }
    /// Claim the event and schedule owned work. Later events may overlap.
    public static func handled(
        _ body: @escaping @isolated(any) @Sendable (Execution<C>) async throws -> Void
    ) -> Self {
        Self(passes: false) { try await body($0) }
    }
}

/// A chain of exact-type event handlers. Register each type once per definition.
public struct EventHandlers<C: Cycle>: Sendable {
    var entries: [ObjectIdentifier: @MainActor @Sendable (any Sendable) -> EventResponse<C>] = [:]

    /// Begin routing events of the exact runtime type on the main actor.
    public static func on<E: Sendable>(
        _ type: E.Type, _ handler: @escaping @MainActor @Sendable (E) -> EventResponse<C>
    ) -> Self { Self().on(type, handler) }

    /// Add another event type. Registering the same type twice is invalid.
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

extension Execution {
    /// Active ephemerals can intercept immediately. Initializing residents defer
    /// ordinary admission until startup has established their initial subtree.
    /// Routing may continue after this call returns. Put fallback handling at
    /// the root of the route.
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
                node.timing.info.log(.routed(passes: response.passes))
                guard let work = response.work else { return response.passes }
                node.launch {
                    do { try await ExecutionOwner(self.node.id).run { try await work(self) } } catch {
                        if !CancellationReason.isCancellation(error) {
                            Logger(subsystem: "eu.lelfe.hajime", category: "events")
                                .error(
                                    "Event work failed: \(String(reflecting: type(of: error)), privacy: .public)")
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

    func deliver(draining receiver: CycleNode? = nil) {
        var tail = remaining
        while let recipient = tail.popFirst() {
            guard let node = recipient.node, !node.closed else { continue }
            if receiver !== node && node.defersDelivery {
                var waiting = self
                waiting.remaining = [recipient] + tail
                node.timing.info.log(.queued)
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

    fileprivate var defersDelivery: Bool {
        if case .initializing = phase { return true }
        return draining || !inbox.isEmpty
    }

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
        // Ready observers may send before the first queued route reaches a child.
        // Keep these events behind the entry point's original admissions.
        if case .ready = phase, !inbox.isEmpty { return }
        routeIncoming()
    }

    private func routeIncoming() {
        guard !routing else { return }
        routing = true
        defer {
            routing = false
            incoming.removeAll()
        }
        var index = 0
        while index < incoming.count && !closed {
            let input = incoming[index]
            index += 1
            let type = ObjectIdentifier(Swift.type(of: input))
            if case .initializing = phase {
                let early = snapshot(type).filter { $0.node?.resident == false }
                Route(
                    event: input, type: type, remaining: early[...],
                    deferred: Set(early.compactMap { $0.node?.id }), admission: Recipient(node: self)
                ).deliver()
            } else {
                admitOrdinary(input, type: type, excluding: [])
            }
        }
    }

    func admitOrdinary(
        _ event: any Sendable, type: ObjectIdentifier, excluding: Set<UUID>, fromInbox: Bool = false
    ) {
        var route = Route(event: event, type: type, remaining: [])
        if case .initializing = phase {
            route.deferred = excluding
            timing.info.log(.queued)
            inbox.append(route)
            return
        }
        let candidates = snapshot(type, excluding: excluding)
        // A ready branch must not block an active interceptor behind an unready resident.
        let ordered =
            candidates.filter { $0.node?.resident == false } + candidates.filter { $0.node?.resident == true }
        route.remaining = ordered[...]
        route.deliver(draining: fromInbox ? self : nil)
    }

    func drainInbox() {
        guard !draining else { return }
        draining = true
        let wasRouting = routing
        routing = true
        // A handler may synchronously send through a different entry point.
        // Those routes join the tail even when this node is already ready.
        var index = 0
        while index < inbox.count {
            let route = inbox[index]
            index += 1
            if let excluded = route.deferred {
                if !closed { admitOrdinary(route.event, type: route.type, excluding: excluded, fromInbox: true) }
            } else {
                route.deliver(draining: self)
            }
        }
        inbox.removeAll()
        routing = wasRouting
        draining = false
        if !incoming.isEmpty { routeIncoming() }
    }
}
