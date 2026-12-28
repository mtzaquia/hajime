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

extension Hajime {
    /// Start a root with an existing plan as its entire startup.
    ///
    /// Equivalent to `Hajime.start("app") { _ in plan }`. The root owns the
    /// plan's steps, reports their progress and becomes ready on success.
    /// Use the builder to access the starting cycle or add background work.
    @MainActor
    public static func start(
        _ name: String, with plan: Plan, instrumentation: Instrumentation = .automatic,
        events: @MainActor () -> Events<Never>? = { nil },
        onStop: (@isolated(any) @Sendable (State) async -> Void)? = nil
    ) -> Cycle {
        start(name, instrumentation: instrumentation, { _ in plan }, events: events, onStop: onStop)
    }

    /// Installs the root’s event handlers and starts initialization immediately on the main actor.
    ///
    /// Keep the returned owner alive. Use stable diagnostic names without personal data.
    /// Descendants inherit the root's instrumentation unless a spawn overrides it.
    /// Omit `events` for an owner that only coordinates work. A cycle queues
    /// matching events during startup and lets unrelated events pass through.
    /// Hajime calls `onStop` once after work and children have returned. The
    /// closure preserves its declared isolation and receives the terminal
    /// outcome. Use `@MainActor` for UI cleanup and handle errors in the closure.
    ///
    /// Startup receives a handle to the root's state and children. Capturing
    /// it in a step does not keep the returned owner alive. Use `_ in` when
    /// a closure doesn't need its argument.
    @MainActor
    public static func start(
        _ name: String, instrumentation: Instrumentation = .automatic,
        @PlanBuilder<Startup> _ startup: @MainActor (Cycle) -> PlanBuilder<Startup>? = { _ in nil },
        events: @MainActor () -> Events<Never>? = { nil },
        onStop: (@isolated(any) @Sendable (State) async -> Void)? = nil
    ) -> Cycle {
        let node = CycleNode(name, instrumentation: instrumentation)
        let root = Cycle(node)
        node.onStop = onStop
        node.activate(startup(Cycle(node, ownsLifetime: false)), events: events())
        return root
    }

    /// A main-actor owner of initialization, event delivery, plans and child lifetimes.
    ///
    /// Keep the root alive until shutdown. A parent retains its children through teardown.
    /// Dropping the root requests cancellation. Call `await stop()` to wait for cleanup.
    @MainActor
    public class Cycle: Observable {
        let node: CycleNode
        private let ownsLifetime: Bool

        init(_ node: CycleNode, ownsLifetime: Bool = true) {
            self.node = node
            self.ownsLifetime = ownsLifetime
        }

        // Keep the Swift 6.3 optimizer workaround on both deinitializers (swiftlang/swift#90385).
        @_optimize(none)
        isolated deinit {
            if ownsLifetime { node.close(CancellationReason.scopeEnded) }
        }

        /// The diagnostic name. Only shared residents and matching ephemerals use it for lookup.
        public nonisolated var name: String { node.name }

        /// The current observable phase.
        public var state: State { node.status.state }

        /// The current phase followed by transitions until this cycle ends.
        public var stateUpdates: AsyncStream<State> { node.status.updates }

        /// Whether initialization succeeded and the cycle is still active.
        public var isReady: Bool { node.isReady }

        /// Wait for this specific lifetime. Use `cycle.ready` in a plan or
        /// `try await cycle.ready()` directly. Replacement throws `.replaced`.
        public nonisolated var ready: Step { ready(timeout: nil) }

        /// Wait for this lifetime only. Expiry throws ``Hajime/Timeout`` and leaves startup running.
        public func ready(timeout: Duration?) async throws {
            try await node.waitUntilReady(timeout: timeout)
        }

        /// Build a readiness step whose timeout starts each time it runs.
        public nonisolated func ready(timeout: Duration?) -> Step {
            Step("readiness") { [node] in try await node.waitUntilReady(timeout: timeout) }
        }

        /// Return this parent’s ready shared resident, waiting for creation if needed.
        /// Use `let session = try await app.ready(.resident("session"))`.
        ///
        /// Follows replacements under this parent. One optional timeout covers creation,
        /// startup and all replacements. A failed startup throws its original error
        /// to current and later callers until the next matching spawn. Explicit stop
        /// ends current waits only. Independent residents never satisfy this wait.
        /// Cancelling this caller or reaching the timeout leaves the resident running.
        @discardableResult
        public func ready(_ resident: Resident, timeout: Duration? = nil) async throws -> Cycle {
            try await node.waitUntilReady(resident, timeout: timeout)
        }

        /// Resolve a shared resident on each run, following replacements and reporting
        /// the last startup failure until a new attempt begins.
        /// For example, `app.ready(.resident("session"))` waits for the session child.
        public nonisolated func ready(_ resident: Resident, timeout: Duration? = nil) -> Step {
            Step("readiness") { [node] in
                _ = try await node.waitUntilReady(resident, timeout: timeout)
            }
        }

        /// The total declared startup steps, including conditional steps.
        public nonisolated var stepCount: Int { node.progress.stepCount }

        /// Latest reached phases followed by live startup progress, including background work.
        /// Ends after teardown. Later subscribers receive the final snapshot and then finish.
        public nonisolated var progress: AsyncStream<BootProgress> { node.progress.subscribe() }

        /// Failures contained after startup released background work.
        public nonisolated var nonFatalFailures: [StepFailure] { node.progress.failures }

        /// Start an independent resident with an existing plan. Each call runs
        /// the plan in a new child, even when another child has the same label.
        public func spawn(
            _ name: String, with plan: Plan, instrumentation: Instrumentation? = nil,
            events: @MainActor () -> Events<Never>? = { nil },
            onStop: (@isolated(any) @Sendable (State) async -> Void)? = nil
        ) -> Cycle {
            spawn(name, instrumentation: instrumentation, { _ in plan }, events: events, onStop: onStop)
        }

        /// Start an independent resident. Each call creates a new child, even
        /// when another child has the same label. Wait with `try await child.ready()`.
        ///
        /// Startup receives the child. It inherits instrumentation unless overridden.
        /// Stopping the parent stops every child and waits for each `onStop` closure.
        public func spawn(
            _ name: String,
            instrumentation: Instrumentation? = nil,
            @PlanBuilder<Startup> _ startup: @MainActor (Cycle) -> PlanBuilder<Startup>? = { _ in nil },
            events: @MainActor () -> Events<Never>? = { nil },
            onStop: (@isolated(any) @Sendable (State) async -> Void)? = nil
        ) -> Cycle {
            node.spawn(
                name, policy: .independent, instrumentation: instrumentation, onStop: onStop, make: { Cycle($0) }
            ) { child in
                child.node.activate(startup(child), events: events())
            }
        }

        /// Start a shared resident with an existing plan. Reuse keeps the
        /// active child's original startup, handlers, instrumentation and cleanup.
        public func spawn(
            _ kind: Resident, with plan: Plan, policy: Resident.Policy = .reuse,
            instrumentation: Instrumentation? = nil,
            events: @MainActor () -> Events<Never>? = { nil },
            onStop: (@isolated(any) @Sendable (State) async -> Void)? = nil
        ) -> Cycle {
            spawn(
                kind, policy: policy, instrumentation: instrumentation, { _ in plan },
                events: events, onStop: onStop
            )
        }

        /// Create or reuse a shared resident under this parent.
        /// After startup failure either policy begins a fresh attempt.
        /// To start it after earlier work, call `spawn` inside a main-actor step
        /// and await `child.ready()` if the next step depends on initialization.
        /// Omit `instrumentation` to inherit timing, or override it for this
        /// subtree. Reuse keeps the original timing, handlers and cleanup.
        /// Choose `.replace` to change the startup work or switch accounts.
        ///
        /// Startup receives the resident. Its `onStop` closure receives the
        /// terminal outcome after work and child cleanup have returned.
        /// A replacement waits for cleanup before starting its own steps.
        public func spawn(
            _ kind: Resident, policy: Resident.Policy = .reuse,
            instrumentation: Instrumentation? = nil,
            @PlanBuilder<Startup> _ startup: @MainActor (Cycle) -> PlanBuilder<Startup>? = { _ in nil },
            events: @MainActor () -> Events<Never>? = { nil },
            onStop: (@isolated(any) @Sendable (State) async -> Void)? = nil
        ) -> Cycle {
            let matching: Policy = policy == .reuse ? .reuse : .replace
            return node.spawn(
                kind.name, policy: matching, instrumentation: instrumentation, onStop: onStop, make: { Cycle($0) }
            ) { child in
                child.node.activate(startup(child), events: events())
            }
        }

        /// Register an ephemeral with an existing plan. An early callback waits
        /// for successful startup. Use the builder if a step needs the pending handle.
        public func spawn<Output: Sendable>(
            _ kind: Ephemeral<Output>.Kind, with plan: Plan, policy: Policy = .independent,
            instrumentation: Instrumentation? = nil,
            events: @MainActor () -> Events<@MainActor () async throws -> Output>? = { nil },
            onStop: (@isolated(any) @Sendable (State) async -> Void)? = nil
        ) -> Ephemeral<Output> {
            spawn(
                kind, policy: policy, instrumentation: instrumentation, { _ in plan },
                events: events, onStop: onStop
            )
        }

        /// Registers an ephemeral immediately. Omit handlers to finish it directly through its handle.
        /// The first direct finish or event response reserves the result.
        /// Omit `instrumentation` to inherit timing, or override it for this
        /// subtree. Reuse keeps the original timing, handlers and cleanup.
        ///
        /// Matching includes the output type. Keep the handler free of side effects.
        /// While finishing it still classifies duplicates but never reruns completion.
        ///
        /// Startup receives the pending child. It can accept an early answer
        /// and completes only after successful startup. The `onStop` closure
        /// receives the outcome before `value` is published. Handle cleanup errors
        /// in the closure. Cancelling a reader alone never triggers cleanup.
        public func spawn<Output: Sendable>(
            _ kind: Ephemeral<Output>.Kind, policy: Policy = .independent,
            instrumentation: Instrumentation? = nil,
            @PlanBuilder<Startup> _ startup: @MainActor (Ephemeral<Output>) -> PlanBuilder<Startup>? = { _ in nil },
            events: @MainActor () -> Events<@MainActor () async throws -> Output>? = { nil },
            onStop: (@isolated(any) @Sendable (State) async -> Void)? = nil
        ) -> Ephemeral<Output> {
            node.spawn(
                kind.name, policy: policy, instrumentation: instrumentation, onStop: onStop, make: Ephemeral<Output>.init
            ) { child in
                child.node.activate(startup(child), events: events()) { [weak child] action in
                    child?.finish(action)
                }
            }
        }

        /// Submit a named plan immediately and return its ``Hajime/Submission``.
        ///
        /// The cycle accepts work even from a cancelled task. Check
        /// `Task.checkCancellation()` first if a stale request should be skipped.
        /// The builder runs synchronously, including on reuse. Put effects in
        /// steps. Use a stable name without personal data for matching and logs.
        /// Read `value` to wait for the outcome or use `wait` in another plan.
        @discardableResult
        public func submit(
            _ name: String, policy: Policy = .independent,
            @PlanBuilder<Plan> _ content: () -> PlanBuilder<Plan>
        ) -> Submission {
            submit(Plan(name, content), policy: policy)
        }

        /// Selects a cycle-owned execution before returning. An explicit name
        /// matches across submissions. An unnamed plan matches only its copies.
        /// Reusing a pending execution returns the same ``Hajime/Submission``.
        /// Submissions wait for a replaced cycle's cleanup, but can run during startup.
        ///
        /// Replacement requests cancellation immediately and waits for cleanup
        /// before executing the next plan. Discarding this result or cancelling
        /// one reader leaves the plan running. A cancelled task can still submit,
        /// reuse or replace work. Awaiting `value` in that task throws `.reader`.
        /// A stopped cycle rejects submissions with `.scopeEnded`. Each failed
        /// execution logs its name and error type, even when a reader handles it.
        @discardableResult
        public func submit(_ plan: Plan, policy: Policy = .independent) -> Submission {
            node.submit(plan, policy: policy)
        }

        /// Offers an event to handlers for its exact runtime type in this subtree.
        ///
        /// Each send snapshots matching recipients, newest children first. Cycles
        /// without a match never delay delivery. The call returns without waiting
        /// for asynchronous response plans or resident readiness.
        ///
        /// If a resident stops, fails startup or is replaced before delivery,
        /// queued events continue to the remaining original recipients. A
        /// replacement never inherits them. Stopping a running response plan
        /// ends that delivery, including a pending pass.
        public func send(_ event: any Sendable) { node.send(event) }

        /// Detach this subtree and join its work. Events still queued for readiness
        /// can reach surviving handlers outside the subtree. A member only requests
        /// cancellation because joining its own operation would suspend it forever.
        public func stop() async { await node.stop() }
    }
}

extension PlanBuilder {
    @available(*, unavailable, message: "Use child.ready for an existing cycle or call spawn inside a Step")
    public static func buildExpression<Child: Hajime.Cycle>(_ child: Child) -> Self {
        fatalError("Unavailable")
    }

    @available(*, unavailable, message: "Use pending.wait for an existing void child or call spawn inside a Step and await its value")
    public static func buildExpression(_ child: Hajime.Ephemeral<Void>) -> Self {
        fatalError("Unavailable")
    }

    @available(*, unavailable, message: "Read the child's value explicitly inside a Step")
    public static func buildExpression<Output>(_ child: Hajime.Ephemeral<Output>) -> Self {
        fatalError("Unavailable")
    }
}
