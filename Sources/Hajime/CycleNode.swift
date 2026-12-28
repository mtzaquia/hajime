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

@MainActor @Observable
final class CycleStatus {
    var state = Hajime.State.initializing {
        didSet {
            for observer in observers.values {
                observer.yield(state)
                if state.isTerminal { observer.finish() }
            }
            if state.isTerminal { observers.removeAll() }
        }
    }

    @ObservationIgnored private var observers: [UUID: AsyncStream<Hajime.State>.Continuation] = [:]

    var updates: AsyncStream<Hajime.State> {
        let (stream, sink) = AsyncStream.makeStream(of: Hajime.State.self)
        sink.yield(state)
        if state.isTerminal { sink.finish() }
        else {
            let id = UUID()
            observers[id] = sink
            sink.onTermination = { [weak self] _ in
                Task { @MainActor in self?.observers[id] = nil }
            }
        }
        return stream
    }
}

// Tasks hold the node. Only the public handle owns its lifetime.
@MainActor
final class CycleNode<Event: Sendable> {
    typealias Handle = Hajime.Cycle<Event>
    private struct Recipient { weak var node: CycleNode? }
    private typealias Route = ArraySlice<Recipient>
    private enum Decision { case pass(Plan?), handled(Plan?) }

    let name: String
    let boot: Bootstrap
    let scope: Scope
    let status = CycleStatus()
    var publish: ((Error?) -> Void)?
    private let id = UUID()
    private let instrumentation: Instrumentation
    private weak var parent: CycleNode?
    private var children: [Handle] = []
    private var matches = false
    private var predecessor: Task<Void, Never>?
    private var handler: ((Event) -> Decision)?
    private var inbox: [(event: Event, remaining: Route)] = []
    private var work: [UUID: Task<Void, Never>] = [:]
    private var teardown: Task<Void, Never>?
    private(set) var stopped = false

    init(_ name: String, instrumentation: Instrumentation, startup: PlanBuilder<Hajime.Startup>?,
         after predecessor: Task<Void, Never>? = nil) {
        self.name = name
        self.instrumentation = instrumentation
        self.predecessor = predecessor
        scope = Scope(instrumentation: instrumentation)
        if let startup {
            boot = Bootstrap(name, instrumentation: instrumentation) { return startup }
        } else if predecessor != nil {
            boot = Bootstrap(name, instrumentation: instrumentation) {}
        } else {
            boot = .ready
        }
    }

    func spawn<Child: Handle>(
        _ name: String, policy: Hajime.Policy, startup: () -> PlanBuilder<Hajime.Startup>?,
        make: (CycleNode) -> Child, activate: (Child) -> Void
    ) -> Child {
        let previous = policy == .independent ? nil : children.last {
            $0.node.matches && $0.name == name && type(of: $0) == Child.self
        }
        if policy == .reuse, let existing = previous as? Child, !existing.node.stopped {
            return existing
        }
        previous?.node.close(CancellationReason.replaced)
        let next = CycleNode(name, instrumentation: instrumentation, startup: startup(), after: previous?.node.teardown)
        let child = make(next)
        guard !stopped else {
            next.close(CancellationReason.scopeEnded)
            return child
        }
        next.matches = policy != .independent
        next.parent = self
        children.append(child)
        activate(child)
        return child
    }

    func activate<End>(_ onEvent: @escaping @MainActor (Event) -> Hajime.Response<End>,
                       finish: ((End) -> Void)? = nil) {
        handler = { [weak self] event in
            let response = onEvent(event)
            // During completion only matching duplicates are still consumed.
            if self?.status.state == .finishing {
                if case .finish = response.action { return .handled(nil) }
                return .pass(nil)
            }
            switch response.action {
            case .pass(let plan): return .pass(plan)
            case .handled(let plan): return .handled(plan)
            case .finish(let action):
                finish?(action)
                return .handled(nil)
            }
        }
        guard !boot.isReady else {
            status.state = .ready
            return
        }
        boot.start(after: predecessor)
        perform {
            do { try await self.waitUntilReady() }
            catch { self.close(error) }
        }
    }

    var isReady: Bool {
        switch status.state {
        case .ready: true
        case .finishing: !stopped && boot.isReady
        default: false
        }
    }

    private func checkActive() throws {
        guard stopped else { return }
        switch status.state {
        case .failed(let failure): throw failure.error
        case .cancelled(let reason): throw reason
        default: throw CancellationReason.scopeEnded
        }
    }

    func waitUntilReady() async throws {
        try checkActive()
        do {
            try await boot.waitUntilReady()
        } catch {
            if Task.isCancelled { throw CancellationReason.reader }
            try checkActive()
            // A public reader can resume before the startup observer. A rejected
            // self-wait, on the other hand, leaves initialization in progress.
            switch boot.state {
            case .failed, .cancelled: close(error)
            default: break
            }
            throw error
        }
        try checkActive()
        if status.state == .initializing {
            status.state = .ready
            drainInbox()
        }
    }

    func send(_ event: Event) {
        Self.deliver(event, to: route[...])
    }

    private var route: [Recipient] {
        guard !stopped else { return [] }
        return children.reversed().flatMap(\.node.route) + [Recipient(node: self)]
    }

    private var mustQueue: Bool {
        publish == nil && (status.state == .initializing || !inbox.isEmpty)
    }

    private static func deliver(_ event: Event, to route: Route) {
        var remaining = route
        while let recipient = remaining.popFirst() {
            guard let node = recipient.node else { continue }
            guard !node.stopped else { continue }
            if node.mustQueue {
                // Move only the remaining interceptors ahead of this readiness barrier.
                // Already visited nodes are never offered the event again.
                if remaining.contains(where: { $0.node?.publish != nil }) {
                    let interceptors = remaining.filter { $0.node?.publish != nil }
                    let residents = remaining.filter { $0.node?.publish == nil }
                    remaining = (interceptors + [Recipient(node: node)] + residents)[...]
                    continue
                }
                node.inbox.append((event, remaining))
                let depth = node.inbox.count
                if depth >= 64 && depth.nonzeroBitCount == 1 {
                    hajimeLog.hajimeWarning(.queuedEvents(count: depth))
                }
                return
            }
            if !node.passImmediately(event, remaining: remaining) { return }
        }
    }

    private func drainInbox() {
        // A reentrant send joins the tail until the last handler has returned.
        var index = 0
        while index < inbox.count {
            let (event, remaining) = inbox[index]
            index += 1
            if passImmediately(event, remaining: remaining) {
                Self.deliver(event, to: remaining)
            }
        }
        inbox.removeAll()
    }

    private func passImmediately(_ event: Event, remaining: Route) -> Bool {
        guard let decision = handler?(event) else { return true }
        let plan: Plan
        let pass: Bool
        switch decision {
        case .pass(nil): return true
        case .handled(nil): return false
        case .pass(let work?): (plan, pass) = (work, true)
        case .handled(let work?): (plan, pass) = (work, false)
        }
        perform {
            do { try await plan.run(instrumentation: self.instrumentation) }
            catch {
                guard !self.stopped else { return }
                if !Hajime.isCancellation(error) {
                    hajimeLog.hajimeWarning(.eventFailure(errorType: hajimeErrorType(error)))
                }
            }
            if pass && !self.stopped { Self.deliver(event, to: remaining) }
        }
        return false
    }

    func perform(_ action: @escaping @MainActor @Sendable () async -> Void) {
        guard !stopped else { return }
        let key = UUID()
        work[key] = Task {
            defer { work[key] = nil }
            await predecessor?.value
            guard !Task.isCancelled else { return }
            await ExecutionOwner(.operation(id)).run { await action() }
        }
    }

    var containsCaller: Bool {
        guard let owner = ExecutionOwner.current else { return false }
        return contains(owner.id)
    }

    private func contains(_ caller: ExecutionOwner.ID) -> Bool {
        switch caller {
        case .boot(let run) where run.ownerID == boot.ownerID: return true
        case .operation(let key) where key == id || scope.contains(key): return true
        default: return children.contains { $0.node.contains(caller) }
        }
    }

    func stop() async {
        let member = containsCaller
        close(CancellationReason.explicit)
        if !member { await teardown?.value }
    }

    func close(_ reason: (any Error)?) {
        guard !stopped else { return }
        stopped = true
        handler = nil
        inbox.removeAll()
        let error = reason?.operationError
        let descendants = children
        for child in descendants { child.node.close(CancellationReason.scopeEnded) }
        let jobs = Array(work.values)
        for job in jobs { job.cancel() }
        // A replaced step may resume as soon as spawn returns. Signal all
        // cancellation now so its next cancellation check sees the replacement.
        let startup = boot.requestCancellation()
        let members = scope.close().values.compactMap(\.task)
        let prior = predecessor
        teardown = ExecutionOwner.observing {
            Task {
                let warning = Task {
                    try await Task.sleep(for: .seconds(5))
                    hajimeLog.hajimeWarning(.slowCycleStop)
                }
                defer { warning.cancel() }
                for job in jobs { await job.value }
                await startup?.value
                for member in members { await member.value }
                await prior?.value
                for child in descendants { await child.node.teardown?.value }
                boot.finishProgress()
                parent?.children.removeAll { $0.node === self }
                if error == nil { status.state = .finished }
                publish?(error)
                publish = nil
            }
        }
        if let cause = error as? CancellationReason { status.state = .cancelled(cause) }
        else if let error { status.state = .failed(Hajime.Failure(error)) }
    }
}
