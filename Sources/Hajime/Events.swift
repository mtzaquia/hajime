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
    /// Offer an event to matching ``Awaiting`` declarations in this subtree first.
    /// A match reserves the answer synchronously. An initializing entry point holds
    /// unclaimed events for ordinary handlers until ready. A new matcher sees
    /// older queued events of its type before a later send through this entry point.
    /// Reentrant sends join the FIFO queue.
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

enum QueuedEvent {
    case admission(any Sendable, ObjectIdentifier)
    case delivery(Route)
    case consumed
}

@MainActor struct Route {
    let event: any Sendable
    let type: ObjectIdentifier
    var remaining: ArraySlice<Recipient>

    func deliver(draining receiver: CycleNode? = nil) {
        var tail = remaining
        while let recipient = tail.popFirst() {
            guard let node = recipient.node, !node.closed else { continue }
            if receiver !== node && node.defersDelivery {
                var waiting = self
                waiting.remaining = [recipient] + tail
                node.timing.info.log(.queued)
                node.inbox.append(.delivery(waiting))
                return
            }
            var next = self
            next.remaining = tail
            if node.events[type]?(event, { [next] in next.deliver() }) == false { return }
        }
    }
}

extension CycleNode {
    typealias EventHandler = @MainActor (any Sendable, @escaping @MainActor () -> Void) -> Bool

    fileprivate var defersDelivery: Bool {
        if case .initializing = phase { return true }
        return draining || !inbox.isEmpty
    }

    private func snapshot(_ type: ObjectIdentifier) -> (
        interceptors: [Recipient], handlers: [Recipient]
    ) {
        var interceptors: [Recipient] = []
        var ephemerals: [Recipient] = []
        var residents: [Recipient] = []
        func visit(_ node: CycleNode) {
            guard !node.closed else { return }
            for child in node.children.reversed() { visit(child.node) }
            if node.suspension?.interceptor.type == type {
                interceptors.append(Recipient(node: node))
            }
            if node.events[type] != nil {
                if node.resident { residents.append(Recipient(node: node)) }
                else { ephemerals.append(Recipient(node: node)) }
            }
        }
        visit(self)
        return (interceptors, ephemerals + residents)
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
            route(input, type: type)
        }
    }

    private func intercept(_ event: any Sendable, with matchers: [Recipient]) -> Bool {
        for recipient in matchers {
            guard !closed else { return true }
            guard let node = recipient.node, !node.closed, let suspension = node.suspension else { continue }
            let consumed = suspension.offer(event)
            node.timing.info.log(.routed(passes: !consumed))
            if consumed { return true }
        }
        return closed
    }

    private func route(_ event: any Sendable, type: ObjectIdentifier, fromInbox: Bool = false) {
        let recipients = snapshot(type)
        if case .initializing = phase {
            // Each matcher accepts exactly one event type. After this pass it
            // has seen every outstanding admission of that type, in send order.
            let added = recipients.interceptors.filter { recipient in
                guard let node = recipient.node else { return false }
                return visitedMatchers.insert(node.id).inserted
            }
            if !added.isEmpty {
                for index in inbox.indices {
                    guard case .admission(let prior, type) = inbox[index] else { continue }
                    let consumed = intercept(prior, with: added)
                    guard !closed else { return }
                    if consumed { inbox[index] = .consumed }
                }
            }
            guard !intercept(event, with: recipients.interceptors) else { return }
            timing.info.log(.queued)
            inbox.append(.admission(event, type))
            return
        }
        let matchers = fromInbox ? recipients.interceptors.filter { recipient in
            guard let node = recipient.node else { return false }
            return !visitedMatchers.contains(node.id)
        } : recipients.interceptors
        guard !intercept(event, with: matchers) else { return }
        Route(event: event, type: type, remaining: recipients.handlers[...])
            .deliver(draining: fromInbox ? self : nil)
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
            let queued = inbox[index]
            index += 1
            switch queued {
            case .admission(let event, let type):
                if !closed { route(event, type: type, fromInbox: true) }
            case .delivery(let route):
                route.deliver(draining: self)
            case .consumed:
                break
            }
        }
        inbox.removeAll()
        visitedMatchers.removeAll()
        routing = wasRouting
        draining = false
        if !incoming.isEmpty { routeIncoming() }
    }
}
