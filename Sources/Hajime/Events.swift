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

/// What the sender does with an event that no receiver has claimed.
public enum UnclaimedEventPolicy: Sendable {
    /// Discard the event if nobody claims it on its original route.
    ///
    /// This is the default. Delivery can still wait for a receiver on that
    /// route to finish starting. A replacement does not inherit the event.
    case discard

    /// Keep one unclaimed event per sender and exact runtime type, even
    /// when no receiver exists yet.
    ///
    /// Each `.bufferLatest` send replaces the previous buffered event of
    /// that type before routing the new one. Sends with ``discard`` are independent.
    ///
    /// The event stays pending through receiver startup, failure, replacement
    /// and a `.handle(when:)` wait. Stopping the sender discards it. Once a
    /// receiver claims the event, later sends leave its work alone.
    case bufferLatest
}

/// Decide synchronously. Optional work belongs to the handler's execution.
public struct EventResponse<C: Cycle>: Sendable {
    fileprivate enum Decision: Sendable { case handle, wait, pass }
    fileprivate let decision: Decision
    fileprivate var parents: [CycleNode] = []
    fileprivate let work: (@MainActor @Sendable (Execution<C>, RoutedEvent) async throws -> Void)?

    /// Claim the event immediately.
    public static var handled: Self { Self(decision: .handle, work: nil) }

    /// Claim the event immediately, before the scheduled work begins.
    ///
    /// An inline body inherits the main actor inside `.on`. You can also
    /// supply a body isolated to another actor.
    ///
    /// Even two consecutive `.bufferLatest` sends can each start work if the
    /// handler claims both events synchronously.
    public static func handle(
        @_inheritActorContext _ body: @escaping @isolated(any) @Sendable (Execution<C>) async throws -> Void
    ) -> Self {
        Self(decision: .handle) { owner, _ in try await body(owner) }
    }

    /// Pause this event until the receiver and a selected resident are ready together.
    ///
    /// Pass the parent's `[ready:]` lookup directly. The event stays unclaimed
    /// while waiting, so a newer event can replace it under ``UnclaimedEventPolicy/bufferLatest``.
    /// Hajime checks readiness, claims the event and enters the body in one
    /// main-actor turn. Recheck readiness after suspending.
    ///
    /// If the dependency's parent stops or Hajime detects a dependency cycle,
    /// Hajime drops the event and logs it as unhandled.
    @MainActor public static func handle<P: Cycle, Child: Resident>(
        when dependency: (Execution<P>, Child.Type),
        body: @escaping @MainActor @Sendable (Execution<C>, Execution<Child>) async throws -> Void
    ) -> Self {
        conditional((dependency.0.node, dependency.1), body: body)
    }

    /// Keep this event unclaimed until the receiver and all selected residents are ready together.
    ///
    /// Hajime claims the event immediately before entering the main-actor body.
    /// The body receives the owner and each ready child in lookup order, even
    /// across separate roots. Recheck readiness after suspending.
    @MainActor public static func handle<P: Cycle, First: Resident, each Parent: Cycle, each Child: Resident>(
        when first: (Execution<P>, First.Type), _ rest: repeat (Execution<each Parent>, (each Child).Type),
        body: @escaping @MainActor @Sendable (
            Execution<C>, Execution<First>, repeat Execution<each Child>
        ) async throws -> Void
    ) -> Self {
        conditional((first.0.node, first.1), repeat ((each rest).0.node, (each rest).1), body: body)
    }

    @MainActor private static func conditional<each Child: Resident>(
        _ dependencies: repeat (CycleNode, (each Child).Type),
        body: @escaping @MainActor @Sendable (Execution<C>, repeat Execution<each Child>) async throws -> Void
    ) -> Self {
        let targets = (repeat each dependencies)
        var parents: [CycleNode] = []
        for (parent, _) in repeat each dependencies { parents.append(parent) }
        return Self(decision: .wait, parents: parents) { owner, event in
            let children = try await Hajime.resolve(repeat each targets)
            guard !owner.node.closed, !Task.isCancelled, let value = event.value else { return }
            // Releasing a payload can itself run main-actor code.
            defer { withExtendedLifetime(value) {} }
            event.finish()
            owner.info.log(.routed(passes: false))
            try await body(owner, repeat each children)
        }
    }

    /// Let the next recipient try the event immediately without claiming it.
    public static var passed: Self { Self(decision: .pass, work: nil) }

    /// Run owned work without claiming the event, then continue if the owner survives.
    ///
    /// An inline body inherits the main actor inside `.on`. You can also
    /// supply a body isolated to another actor.
    ///
    /// Replacing a buffered event ends further delivery. Work already running continues.
    public static func pass(
        @_inheritActorContext _ body: @escaping @isolated(any) @Sendable (Execution<C>) async throws -> Void
    ) -> Self {
        Self(decision: .pass) { owner, _ in try await body(owner) }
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
    /// Reentrant sends join the FIFO queue. This uses ``UnclaimedEventPolicy/discard``.
    public func send<E: Sendable>(_ event: E) {
        send(event, unclaimed: .discard)
    }

    /// Send an event through this subtree and choose what happens if it goes unclaimed.
    ///
    /// Use ``UnclaimedEventPolicy/bufferLatest`` on the execution that survives receiver
    /// replacement. For example, `entry.send(link, unclaimed: .bufferLatest)` keeps
    /// the latest pending link even before the first window starts. A new
    /// window can claim it if the previous window stops before delivery.
    ///
    /// ``UnclaimedEventPolicy/discard`` behaves like ``send(_:)``.
    public func send<E: Sendable>(_ event: E, unclaimed: UnclaimedEventPolicy) {
        node.admit(event, unclaimed: unclaimed)
    }

    func configure() {
        node.requests = definition.requests.entries.mapValues { handler in
            { [self] pending in try await handler(self, pending) }
        }
        node.events = definition.events.entries.mapValues { handler in
            { [self] route in
                guard let value = route.event.value else { return false }
                let response = ExecutionOwner.observing { handler(value) }
                return apply(response, to: route)
            }
        }
    }

    private func apply(_ response: EventResponse<Definition>, to route: Route) -> Bool {
        let event = route.event
        switch response.decision {
        case .handle:
            event.finish()
            info.log(.routed(passes: false))
        case .wait:
            // A reentrant send can replace this event inside the decision.
            guard event.value != nil else { return false }
            info.log(.queued)
        case .pass:
            info.log(.routed(passes: true))
        }
        guard let work = response.work else { return response.decision == .pass }
        guard !node.closed else {
            event.receiverStopped(node, waitingFor: response.parents)
            return false
        }
        let job = node.launch(cancellableAdmission: response.decision == .wait) {
            do {
                try await ExecutionOwner(self.node.id).run { try await work(self, event) }
            } catch {
                if response.decision == .wait, event.value != nil, !self.node.closed {
                    event.unhandled(error)
                } else if !CancellationReason.isCancellation(error) {
                    eventLog.error("Event work failed: \(String(reflecting: type(of: error)), privacy: .public)")
                }
            }
            if response.decision == .pass && !self.node.closed {
                event.state = .routing
                route.deliver()
            }
        }
        if event.sender != nil {
            event.state = .waiting(node.id, response.decision == .wait ? job : nil, response.parents)
        }
        return false
    }
}

private let eventLog = Logger(subsystem: "eu.lelfe.hajime", category: "events")

// Queues and suspended routes refer to the same event. Only the sending
// execution retains a buffered event after the route runs out.
@MainActor final class RoutedEvent {
    let type: ObjectIdentifier
    private(set) var value: (any Sendable)?
    weak var sender: CycleNode?
    enum State {
        case admitting
        case routing
        case waiting(UUID, Task<Void, Never>?, [CycleNode])
        case unclaimed
    }
    var state = State.admitting
    weak var queuedAt: CycleNode?
    var visited: Set<UUID> = []

    init(_ value: any Sendable) {
        type = ObjectIdentifier(Swift.type(of: value))
        self.value = value
    }

    func finish() {
        if let sender, sender.pendingEvents[type] === self { sender.pendingEvents[type] = nil }
        sender = nil
        state = .routing
        value = nil
    }

    func discard() {
        if case .waiting(_, let task, _) = state { task?.cancel() }
        // A lock can last indefinitely. Do not accumulate obsolete routes.
        if let queuedAt, !queuedAt.draining {
            queuedAt.inbox.removeAll { $0.event === self }
        }
        finish()
    }

    func unhandled(_ error: any Error) {
        finish()
        let cause = error is DependencyCycle ? "DependencyCycle" : "parentStopped"
        eventLog.error("Unhandled event: \(cause, privacy: .public)")
    }

    func receiverStopped(_ receiver: CycleNode, waitingFor parents: [CycleNode]) {
        // A parent may have stopped before the waiter could resume. A receiver's
        // own teardown notifies it before its descendants, so that case retries.
        if parents.contains(where: { $0 !== receiver && $0.hasNotifiedStop }) {
            unhandled(CancellationReason.parentStopped)
        } else {
            retry()
        }
    }

    func retry() {
        guard let sender, !sender.closed else { return }
        state = .routing
        sender.enqueue(self)
    }
}

@MainActor struct Recipient {
    weak var node: CycleNode?
}

enum QueuedEvent {
    case admission(RoutedEvent)
    case delivery(Route)

    @MainActor var event: RoutedEvent {
        switch self {
        case .admission(let event): event
        case .delivery(let route): route.event
        }
    }
}

@MainActor struct Route {
    let event: RoutedEvent
    var remaining: ArraySlice<Recipient>

    func deliver(draining receiver: CycleNode? = nil) {
        guard event.value != nil else { return }
        if receiver?.closed == true, event.sender != nil {
            event.retry()
            return
        }
        var tail = remaining
        while let recipient = tail.popFirst() {
            guard let node = recipient.node, !node.closed else { continue }
            if receiver !== node && node.defersDelivery {
                var waiting = self
                waiting.remaining = [recipient] + tail
                node.timing.info.log(.queued)
                event.queuedAt = node
                node.inbox.append(.delivery(waiting))
                return
            }
            var next = self
            next.remaining = tail
            if event.sender != nil { event.visited.insert(node.id) }
            if node.events[event.type]?(next) == false || event.value == nil { return }
        }
        // A callback may have registered another recipient during delivery.
        event.retry()
    }
}

extension CycleNode {
    typealias EventHandler = @MainActor (Route) -> Bool

    func offerPendingEvents() {
        guard !closed, !events.isEmpty else { return }
        var ancestor = parent
        while let sender = ancestor {
            for type in events.keys {
                if let event = sender.pendingEvents[type], case .unclaimed = event.state { event.retry() }
            }
            ancestor = sender.parent
        }
    }

    func stopEventDelivery() {
        for event in pendingEvents.values { event.discard() }
        var ancestor = parent
        while let sender = ancestor {
            for event in sender.pendingEvents.values {
                event.visited.remove(id)
                if case .waiting(id, _, let parents) = event.state {
                    event.receiverStopped(self, waitingFor: parents)
                }
            }
            ancestor = sender.parent
        }
    }

    fileprivate var defersDelivery: Bool {
        if case .initializing = phase { return true }
        return draining || !inbox.isEmpty
    }

    private func snapshot(_ event: RoutedEvent) -> (
        interceptors: [Recipient], handlers: [Recipient]
    ) {
        var interceptors: [Recipient] = []
        var ephemerals: [Recipient] = []
        var residents: [Recipient] = []
        func visit(_ node: CycleNode) {
            guard !node.closed else { return }
            for child in node.children.reversed() { visit(child.node) }
            if case .admitting = event.state, node.suspension?.interceptor.type == event.type {
                interceptors.append(Recipient(node: node))
            }
            if node.events[event.type] != nil, !event.visited.contains(node.id) {
                if node.resident { residents.append(Recipient(node: node)) }
                else { ephemerals.append(Recipient(node: node)) }
            }
        }
        visit(self)
        return (interceptors, ephemerals + residents)
    }

    func admit(_ value: any Sendable, unclaimed: UnclaimedEventPolicy) {
        guard !closed else { return }
        let event = RoutedEvent(value)
        if unclaimed == .bufferLatest {
            event.sender = self
            pendingEvents.updateValue(event, forKey: event.type)?.discard()
        }
        enqueue(event)
    }

    fileprivate func enqueue(_ event: RoutedEvent) {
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
            // A payload's deinitializer can send through this execution.
            // Release it outside the array's exclusive mutation.
            withExtendedLifetime(incoming) { incoming.removeAll() }
        }
        var index = 0
        while index < incoming.count && !closed {
            let input = incoming[index]
            index += 1
            route(input)
        }
    }

    private func intercept(_ event: RoutedEvent, with matchers: [Recipient]) -> Bool {
        for recipient in matchers {
            guard !closed, let value = event.value else { return true }
            guard let node = recipient.node, !node.closed else { continue }
            let consumed = node.offer(value)
            node.timing.info.log(.routed(passes: !consumed))
            if consumed {
                event.finish()
                return true
            }
        }
        return closed
    }

    private func route(_ event: RoutedEvent, fromInbox: Bool = false) {
        guard event.value != nil else { return }
        let recipients = snapshot(event)
        if case .initializing = phase {
            // Each matcher accepts exactly one event type. After this pass it
            // has seen every outstanding admission of that type, in send order.
            let added = recipients.interceptors.filter { recipient in
                guard let node = recipient.node else { return false }
                return visitedMatchers.insert(node.id).inserted
            }
            if !added.isEmpty {
                for case .admission(let prior) in inbox where prior.type == event.type {
                    _ = intercept(prior, with: added)
                    guard !closed else { return }
                }
            }
            guard !intercept(event, with: recipients.interceptors) else { return }
            timing.info.log(.queued)
            event.queuedAt = self
            inbox.append(.admission(event))
            return
        }
        let matchers = fromInbox ? recipients.interceptors.filter { recipient in
            guard let node = recipient.node else { return false }
            return !visitedMatchers.contains(node.id)
        } : recipients.interceptors
        guard !intercept(event, with: matchers) else { return }
        if recipients.handlers.isEmpty && recipients.interceptors.isEmpty {
            event.state = .unclaimed
            return
        }
        event.state = .routing
        Route(event: event, remaining: recipients.handlers[...])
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
            queued.event.queuedAt = nil
            switch queued {
            case .admission(let event):
                if !closed { route(event, fromInbox: true) }
            case .delivery(let route):
                route.deliver(draining: self)
            }
        }
        visitedMatchers.removeAll()
        routing = wasRouting
        draining = false
        withExtendedLifetime(inbox) { inbox.removeAll() }
        if !incoming.isEmpty { routeIncoming() }
    }
}
