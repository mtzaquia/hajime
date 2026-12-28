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

// Swift 6.3.3 crashes optimizing an isolated deinit on the generic Cycle.
// Only the root needs this guard. Parents retain children through teardown.
@MainActor
private final class RootLifetime {
    private let close: @MainActor () -> Void

    init(_ close: @escaping @MainActor () -> Void) { self.close = close }

    isolated deinit { close() }
}

extension Hajime {
    /// Register the root handler and start initialization immediately on the main actor.
    ///
    /// Keep the returned owner alive. Use stable diagnostic names without personal data.
    /// Its instrumentation applies to startup, descendant cycles and their plans.
    @MainActor
    public static func start<Event: Sendable>(
        _ name: String, events: Event.Type, instrumentation: Instrumentation = .automatic,
        @PlanBuilder<Startup> _ startup: () -> PlanBuilder<Startup>? = { nil },
        onEvent: @escaping @MainActor (Event) -> Response<Never> = { _ in .pass }
    ) -> Cycle<Event> {
        let node = CycleNode<Event>(name, instrumentation: instrumentation, startup: startup())
        let root = Cycle(root: node)
        node.activate(onEvent)
        return root
    }

    /// A main-actor owner of initialization, event delivery, plans and child lifetimes.
    ///
    /// Keep the root alive until shutdown. A parent retains its children through teardown.
    /// Dropping the root requests cancellation. Call `await stop()` to wait for cleanup.
    @MainActor
    public class Cycle<Event: Sendable>: Observable {
        let node: CycleNode<Event>
        private let lifetime: RootLifetime?

        fileprivate init(root node: CycleNode<Event>) {
            self.node = node
            lifetime = RootLifetime { node.close(CancellationReason.scopeEnded) }
        }

        init(_ node: CycleNode<Event>) {
            self.node = node
            lifetime = nil
        }

        /// The diagnostic name used for startup and matching child lifetimes.
        public nonisolated var name: String { node.name }

        /// The current observable phase.
        public var state: State { node.status.state }

        /// The current phase followed by transitions until this cycle ends.
        public var stateUpdates: AsyncStream<State> { node.status.updates }

        /// Whether initialization succeeded and the cycle is still active.
        public var isReady: Bool { node.isReady }

        /// A reusable dependency. Use `cycle.ready` in a plan or `try await cycle.ready()` directly.
        public nonisolated var ready: Step {
            Step("readiness") { [node] in try await node.waitUntilReady() }
        }

        /// The total declared startup steps, including conditional steps.
        public nonisolated var stepCount: Int { node.boot.stepCount }

        /// Latest reached phases followed by live startup progress, including background work.
        /// Ends after teardown. Later subscribers receive the final snapshot and then finish.
        public nonisolated var progress: AsyncStream<BootProgress> { node.boot.progress }

        /// Failures contained after startup released background work.
        public nonisolated var nonFatalFailures: [StepFailure] { node.boot.nonFatalFailures }

        /// Start a resident. Matching is local to this parent and lifetime kind.
        public func spawn(
            _ kind: Resident, policy: Policy = .independent,
            @PlanBuilder<Startup> _ startup: () -> PlanBuilder<Startup>? = { nil },
            onEvent: @escaping @MainActor (Event) -> Response<Never> = { _ in .pass }
        ) -> Cycle {
            node.spawn(kind.name, policy: policy, startup: startup, make: Cycle.init(_:)) { child in
                child.node.activate(onEvent)
            }
        }

        /// Start an ephemeral. Its first finish response reserves the result.
        ///
        /// Matching includes the output type. Keep the handler free of side effects.
        /// While finishing it still classifies duplicates but never reruns completion.
        public func spawn<Output: Sendable>(
            _ kind: Ephemeral<Output>, policy: Policy = .independent,
            @PlanBuilder<Startup> _ startup: () -> PlanBuilder<Startup>? = { nil },
            onEvent: @escaping @MainActor (Event) -> Reply<Output>
        ) -> Pending<Output> {
            node.spawn(kind.name, policy: policy, startup: startup, make: Pending<Output>.init) { child in
                child.node.activate(onEvent) { [weak child] action in child?.complete(action) }
            }
        }

        /// Run a named plan under this owner. Cancelling the caller ends only its wait.
        public func run(
            _ name: String, policy: Policy = .independent,
            @PlanBuilder<Plan> _ content: () -> PlanBuilder<Plan>
        ) async throws {
            try await run(Plan(name, content), policy: policy)
        }

        /// Run a reusable plan, matching explicit names or copies of an unnamed plan.
        public func run(_ plan: Plan, policy: Policy = .independent) async throws {
            guard !node.stopped else { throw CancellationReason.scopeEnded }
            try await node.scope.run(plan, policy: policy)
        }

        /// Offer an event to this subtree. Each send snapshots recipients and returns
        /// without waiting for asynchronous response plans or resident readiness.
        public func send(_ event: Event) { node.send(event) }

        /// Revoke delivery and join the subtree. A member only requests cancellation
        /// because joining its own operation would suspend it forever.
        public func stop() async { await node.stop() }

        /// A child with a shared, typed result that remains readable after teardown.
        public final class Pending<Output: Sendable>: Cycle {
            private let result: Resumable<Output>

            override init(_ node: CycleNode<Event>) {
                let result = Resumable<Output>(node.name)
                self.result = result
                super.init(node)
                node.publish = { error in
                    if let error { result.resume(throwing: error) }
                }
            }

            /// Await the original outcome. Cancelling this task removes only this reader.
            /// A member cannot wait for its own enclosing lifetime to finish.
            public var value: Output {
                get async throws {
                    if node.containsCaller { throw DependencyCycle() }
                    return try await result.value
                }
            }

            fileprivate func complete(_ action: @escaping @MainActor () async throws -> Output) {
                let node = self.node
                guard !node.stopped, node.status.state != .finishing else { return }
                node.status.state = .finishing
                node.perform { [result] in
                    do {
                        try await node.waitUntilReady()
                        try Task.checkCancellation()
                        let output = try await action()
                        guard !node.stopped else { return }
                        node.publish = { _ in result.resume(returning: output) }
                        node.close(nil)
                    } catch {
                        node.close(error)
                    }
                }
            }
        }
    }
}

extension PlanBuilder {
    /// Await a specific void callback. For repeated locks, look up the current child inside a step.
    public static func buildExpression<Event>(_ operation: Hajime.Cycle<Event>.Pending<Void>) -> Self {
        buildExpression(Step(operation.name) { try await operation.value })
    }
}
