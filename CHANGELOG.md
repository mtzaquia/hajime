# Changelog

## Unreleased

- Extract reusable properties and functions with `@StepBuilder`. Steps execute as if written inline.
- Flatten directly nested `Parallel` groups so a branch failure cancels all siblings together. `Background` retains its own sequence and budget.
- Define resident and ephemeral lifecycles as Swift types. `Hajime.start` returns an `Execution<Definition>` that owns its children, readiness, progress and teardown.
- Build `steps` and lazy `Awaiting` continuations on the main actor. Step bodies and `.when` conditions keep their own isolation.
- Keep `Hajime.debug` for process-wide debug logging. Match logs to measurements by execution ID.
- Replace children by type or stable ID with `Swappable`. Use direct lookup or wait through replacement.
- Route typed events after initial registration and delegate asynchronous capabilities with requests.
- Resume live and restored operations through one typed `Awaiting` continuation.
- Observe a fixed outcome during teardown and terminal state after cleanup. Trace executions and their parent IDs.
- Remove standalone plans, submissions, string policies, attempt counts and the separate failure snapshot. See the [migration guide](docs/migration.md).

## 2.0.0-beta.10

Hajime 2 lets one app or feature coordinate startup, route events and own work that spans an external callback.

### Added

- Start a root with `Hajime.start`. Use `app.spawn("Account")` for an independent child or `app.spawn(.resident("session"))` for a shared dependency. Pass an existing plan with `with:` or use the startup builder to access the new cycle.
- Wait for one lifetime with `session.ready()`, or use `app.ready(.resident("session"))` to wait for creation and follow replacements. Late callers receive the original startup failure until another attempt begins. An optional timeout limits the wait.
- Route typed events with `events: { .on(…) }` and `send`. A resident queues matching events during startup. An ephemeral can intercept an early callback, including one that unlocks the app.
- Complete a request with `finish()`, `finish(with:)` or `finish { … }`. Several readers can await the same result through `value`. The first accepted answer reserves completion.
- Submit a plan synchronously with `cycle.submit(plan)`. Store its `Hajime.Submission`, await `value` or use `wait` in another plan. Plans and ephemerals support independent execution, reuse and replacement.
- Check conditions on each run with `.when`. Track declared work with `stepCount`, identify completed or skipped steps with `phase.isTerminal` and inspect contained failures through `isNonFatalFailure` and `nonFatalFailures`.
- Start and end traces with `Instrumentation.intervals`. Override instrumentation for one subtree when spawning a child.

### Changed

- Each cycle starts once. Shared residents reuse the active child by default. Choose `policy: .replace` to switch accounts or change the configuration.
- A standalone `Plan` waits for all its work. During cycle startup, `Background(waitingUpTo:)` releases readiness when its budget expires. The work continues and later failures stay within that group.
- Application errors propagate directly. `CancellationReason` distinguishes reader cancellation, explicit cancellation, replacement and shutdown. The cycle owns submitted work even if the caller is already cancelled.

### Fixed

- Stopping a ready cycle revokes readiness and joins outstanding work. Children run `onStop` before their parent. Replacements wait for cleanup even when an observation callback initiates a retry.
- Direct self-waits throw `Hajime.DependencyCycle`. Tasks that outlive a step can wait independently once the step returns.
- Parallel failure cancels siblings waiting on a background budget. A failure recorded before the deadline remains fatal even when tracing or cleanup takes longer.

### Migration notes

- Pin `2.0.0-beta.10` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.10/docs/migration.md#upgrade-from-11). Rename `BootPlan` and `BootStep` to `Plan` and `Step`. Replace `Bootstrap` with a retained `Hajime.Cycle` for shared startup.
- Replace `.nonBlocking(after:)` with `Background(waitingUpTo:)`. Replace `BootSignal` and `.waiting(for:)` with an ephemeral and its `value` or a void handle’s `wait` step. Keep callback validation and cold-return recovery in the app.
- Use `Hajime.isCancellation(error)` to recognize Swift and Hajime cancellation. Rename `BootInstrumentation` to `Instrumentation`, `measurement.bootstrap` to `measurement.name` and `Bootstrap.Failure` to `Hajime.Failure`.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.10)

## 2.0.0-beta.9

Hajime 2 lets one app or feature own startup, incoming events and work that spans an external callback.

### Added

- Start a root with `Hajime.start`. Spawn a resident for a session or an ephemeral for a request such as sign-in or payment. Use the startup parameter to create children from a step.
- Register typed handlers with `events: { .on(…) }`. A resident queues matching events until it is ready. An ephemeral can intercept a callback during startup, including one that unlocks the app.
- Complete a specific request with `finish()`, `finish(with:)` or `finish { … }`. The first accepted answer wins. Multiple readers can await the same outcome through `value`.
- Submit work synchronously with `cycle.submit(plan)` and await the returned handle when needed. Choose independent execution, reuse or replacement for plans and ephemerals.
- Wait for a specific lifetime with `session.ready()` or follow a named resident through creation and replacement with `app.ready(.resident("session"))`. Both waits accept a timeout.
- Evaluate conditions on each run with `.when`. Track declared steps with `stepCount`, completed phases with `phase.isTerminal` and contained failures with `isNonFatalFailure` and `nonFatalFailures`.
- Start and end traces with `Instrumentation.intervals`. A child can override timing for its subtree.

### Changed

- Each cycle starts once. Repeated resident spawns reuse the active child by default. Use `policy: .replace` when switching accounts. The new cycle has its own progress stream and step IDs.
- Run a standalone `Plan` to join all its work. During cycle startup, `Background(waitingUpTo:)` lets the sequence continue when its budget expires. The same work keeps running and later failures stay within that group.
- Application errors propagate directly. `CancellationReason` distinguishes reader cancellation, explicit cancellation, replacement and the end of a parent lifetime.

### Fixed

- Stopping after readiness revokes it and joins outstanding work. Cleanup runs child-first through `onStop`. A replacement and its descendants wait for the previous lifetime’s cleanup before running startup work.
- Direct self-waits throw `Hajime.DependencyCycle`. Tasks that outlive a step can wait independently once that step returns.
- A failing parallel branch cancels siblings waiting on a background budget. A failure recorded before the deadline stays fatal even when a trace handler takes time to return.

### Migration notes

- Pin `2.0.0-beta.9` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.9/docs/migration.md#upgrade-from-11). Rename `BootPlan` and `BootStep` to `Plan` and `Step`. Replace `Bootstrap` with a retained `Hajime.Cycle` for shared startup.
- Replace `.nonBlocking(after:)` with `Background(waitingUpTo:)`. Replace `BootSignal` and `.waiting(for:)` with an ephemeral and its `value` or a void handle’s `wait` step. Keep request validation and cold-return recovery in the app.
- Use `Hajime.isCancellation(error)` to recognize both Swift and Hajime cancellation. Rename `BootInstrumentation` to `Instrumentation`, `measurement.bootstrap` to `measurement.name` and `Bootstrap.Failure` to `Hajime.Failure`.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.9)

## 2.0.0-beta.8

Hajime 2 coordinates application startup, long-lived sessions and one-time callbacks through a shared lifecycle.

### Added

- Run a [plan](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.8/docs/plans.md) directly with `try await plan.run()` to await all its work. Use `.when` to check a condition each time a step or plan runs.
- Start an app with `Hajime.start`. [Spawn resident and ephemeral children](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.8/docs/ownership.md) and run plans under the same owner. Choose independent work, reuse a pending attempt or replace it after cleanup.
- Send [deep links and lifecycle events](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.8/docs/scenarios.md) to the root. Residents queue events until ready. Pending children can claim a callback that unlocks startup. A matching SSO or payment return completes once, even if a duplicate arrives during processing.
- Observe [startup progress](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.8/docs/progress.md) with `stepCount`, `phase.isTerminal` and `isNonFatalFailure`. Inspect contained failures through `nonFatalFailures` and start live traces with `Instrumentation.intervals`.

### Changed

- Each cycle owns one startup. Use `app.ready` inside a plan or `try await app.ready()` elsewhere. Replacing a session gives it a fresh queue and progress stream. Existing readers stay with their original cycle.
- Declare [background work](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.8/docs/bootstrap.md#give-work-a-readiness-budget) with `Background`. Expiring the readiness budget lets startup continue while the same work runs. A later failure ends that group and leaves the app ready.
- Application errors propagate unchanged. [Cancellation reasons](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.8/docs/errors.md) distinguish a cancelled reader, explicit cancellation, replacement and the end of a parent lifetime.

### Fixed

- Stopping after readiness revokes it and joins background work and descendants. A step reports cancellation when it returns. A replacement waits for prior cleanup before starting.
- Direct self-waits throw `Hajime.DependencyCycle`. Tasks that outlive the originating step can wait independently once it returns.
- A failing parallel branch cancels siblings waiting on a background budget. Slow tracing cannot turn a failure observed before the deadline into a background failure.

### Migration notes

- Pin `2.0.0-beta.8` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.8/docs/migration.md#upgrade-from-11). Rename `BootPlan` and `BootStep` to `Plan` and `Step`. Replace `Bootstrap` with a retained `Hajime.Cycle` for shared startup.
- Move `.nonBlocking(after:)` to `Background(waitingUpTo:)`. Replace `BootSignal` and `.waiting(for:)` with a pending child and its `value`. Keep request validation and cold-return recovery in the app.
- Check existing catch clauses. Use `Hajime.isCancellation(error)` to recognize both Swift and Hajime cancellation. Rename `BootInstrumentation` to `Instrumentation`, `measurement.bootstrap` to `measurement.name` and `Bootstrap.Failure` to `Hajime.Failure`.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.8)

## 2.0.0-beta.7

Hajime 2 lets a caller, a session or the application own asynchronous work and gives each a clear cancellation boundary.

### Added

- Run a reusable [`Plan`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/plans.md) with `try await plan.run()` to wait for all its work. Check a condition on each execution with `.when` on a step or plan.
- Share a [callback result](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/resumable.md) with `Resumable<Input>`. The first reader can start a request. A continuation can finish a validated return link after relaunch. Deliver a Swift result with `resume(with:)`.
- Own plans and callbacks in a [`Scope`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/scope.md#choose-a-policy). Use `.reuse` to share pending work, `.replace` to start after previous work returns or `.independent` to run separately. Call `await session.cancel()` to close the scope and join its work.
- Put [`boot.readiness`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/bootstrap.md#connect-a-deep-link) in a deep-link plan. Distinguish the first start from a restart with `.booting(attempt:)` and use `Bootstrap.ready` for previews.
- Read `boot.stepCount` for declared steps and `phase.isTerminal` for final outcomes, including skips. Identify [non-fatal failures](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/progress.md#report-non-fatal-failures) during live delivery and replay with `isNonFatalFailure`.
- Start and stop traces with [`Instrumentation.intervals`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/diagnostics.md#start-and-stop-a-trace). Configure `Scope(instrumentation:)` once for selected work. Each executed resumable phase gets its own run ID.

### Changed

- [Runs and waits](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/errors.md) propagate application errors directly. `CancellationReason` distinguishes a cancelled reader, explicit cancellation, replacement and scope closure. `Hajime.isCancellation(error)` recognizes both Swift and Hajime cancellation.
- `await boot.cancel()` waits for owned work to return. A replacement `start()` schedules immediately and waits for teardown before executing its first step. Pending readiness waits follow the replacement. After five seconds of pending teardown, Hajime logs the outstanding steps.
- [`Background`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/bootstrap.md#give-work-a-readiness-budget) gives a group one shared readiness budget. When it expires, the same work continues. Later failures stop that group, appear in `nonFatalFailures` and emit release warnings.

### Fixed

- Cancelling after readiness revokes readiness. Step progress reports cancellation when the operation returns, so work still cleaning up remains visible.
- A failing parallel branch cancels siblings waiting on a background budget. A failure observed before release still fails initialization if a trace callback delays reporting.
- Direct self-waits throw `Hajime.DependencyCycle`. [Tasks that outlive a step](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/bootstrap.md#start-independent-work-outside-a-step) can wait or cancel as external callers after the originating closure returns.

### Migration notes

- Pin `2.0.0-beta.7` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/migration.md#upgrade-from-11). Replace `BootPlan` and `BootStep` with `Plan` and `Step`. Replace `Bootstrap.run()` with `start()` and `waitUntilReady()` for shared initialization or `plan.run()` for caller-owned work.
- Move `.nonBlocking(after:)` to `Background(waitingUpTo:)`. Replace `BootSignal` and `.waiting(for:)` with `Resumable`. Its result survives restarts. Create a fresh instance for a new request.
- [Review catch clauses](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/migration.md#update-cancellation-handling) even when they still compile. A standalone `catch is CancellationError` misses Hajime cancellation. Rename `BootInstrumentation` to `Instrumentation`, `measurement.bootstrap` to `measurement.name` and `Bootstrap.Failure` to `Hajime.Failure`.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.7)

## 2.0.0-beta.6

Hajime 2.0 lets you run a plan yourself, share it across a session or wait for application readiness, with one way to handle failures and cancellation.

### Added

- Give a [plan](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/plans.md) a name and call `try await plan.run()` to wait for all its work. Use `.when` on a step or plan to check a condition on every run.
- Declare [`Failable<PaymentError>.Plan` or `Failable<PaymentError>.Resumable<Int>`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/plans.md#declare-a-failure-type) to preserve application errors. Pass a throwing function directly to a step, as in `Step("authorize", provider.authorize)`.
- Pass the original application error to an existing handler with [`Hajime.unwrap(error)`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/migration.md#forward-the-original-failure). It removes one `.failed` wrapper and preserves cancellation and dependency cycles.
- Submit a plan with `session.run(plan, policy: .reuse)` or a callback operation with `session.begin(request, policy: .replace)`. A [scope](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/scope.md#choose-a-policy) can share pending work, wait for a replaced attempt to finish or run attempts independently. Matching includes the failure type and keeps plans separate from callbacks.
- Share one [callback result](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/resumable.md) with `Resumable`. The first reader can start a request. A continuation can finish a validated return link after relaunch. Forward a Swift result with `resume(with:)` and check `state.isTerminal` before retrying with a fresh instance.
- Put [`bootstrap.readiness`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/bootstrap.md#connect-a-deep-link) in a deep-link plan. Distinguish the first start from a restart with `.booting(attempt:)` and use `Bootstrap.ready` for previews.
- Read `stepCount` for declared steps and `phase.isTerminal` for final outcomes, including skips. Identify [non-fatal failures](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/progress.md#report-non-fatal-failures) during live delivery and replay with `isNonFatalFailure`.
- Start and stop traces using [`BootInstrumentation.intervals`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/diagnostics.md#start-and-stop-a-trace). If bootstrap teardown takes five seconds, Hajime logs one warning naming the outstanding steps.

### Changed

- Runs and readiness waits throw `ExecutionError`. Switch on `.failed`, `.cancelled` and `.dependencyCycle`. [Cancellation reasons](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/scope.md#identify-cancellation) distinguish a reader leaving, explicit cancellation, replacement and scope closure.
- `await boot.cancel()` joins owned work. A replacement `start()` schedules immediately and waits for teardown before executing its first step. Pending readiness waits follow the replacement.
- [`Background`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/bootstrap.md#give-work-a-readiness-budget) gives a group one shared readiness budget. When it expires, the work continues. Later failures stop that group, appear in `nonFatalFailures` and emit release warnings.

### Fixed

- Cancelling after readiness revokes readiness. Step progress reports cancellation when the operation returns, so work still cleaning up remains visible.
- A failing parallel branch cancels siblings waiting on a background budget. Slow trace handlers cannot change whether a failure blocks readiness.
- Direct self-waits report `.dependencyCycle`. [Tasks that outlive a step](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/bootstrap.md#start-independent-work-outside-a-step) can wait or cancel as external callers after the originating closure returns.

### Migration notes

- Pin `2.0.0-beta.6` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/migration.md). Replace `BootPlan` and `BootStep` with `Plan` and `Step`. Use `Step<any Error>` for helpers that return steps with different failure types. Use `start()` and `waitUntilReady()` for shared initialization or `Plan.run()` for caller-owned work.
- Move `.nonBlocking(after:)` to `Background(waitingUpTo:)`. Replace `BootSignal` and `.waiting(for:)` with `Resumable`. Its outcome survives restarts. Create a fresh instance for a new request.
- [Review catch clauses](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.6/docs/migration.md#update-cancellation-handling) even when they still compile. Use `error.isCancellation` for typed execution errors and `Hajime.isCancellation(error)` when the error type has been erased. In a task closure, use `do throws(ExecutionError<any Error>)` to switch exhaustively on readiness errors.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.6)

## 2.0.0-beta.5

Hajime 2.0 lets you run a plan yourself, share it across a session or wait for application readiness, with one way to handle failures and cancellation.

### Added

- Give a [plan](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/plans.md) a name and call `try await plan.run()` to wait for all its work. Use `.when` on a step or plan to check a condition on every run.
- Declare [`Failable<PaymentError>.Plan` or `Failable<PaymentError>.Resumable<Int>`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/plans.md#declare-a-failure-type) to preserve application errors. Pass a throwing function directly to a step, as in `Step("authorize", provider.authorize)`.
- Submit a plan with `session.run(plan, policy: .reuse)` or a callback operation with `session.begin(request, policy: .replace)`. A [scope](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/scope.md#choose-a-policy) can share pending work, wait for a replaced attempt to finish or run attempts independently. Matching includes the failure type and keeps plans separate from callbacks.
- Share one [callback result](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/resumable.md) with `Resumable`. The first reader can start a request. A continuation can finish a validated return link after relaunch. Forward a Swift result with `resume(with:)` and check `state.isTerminal` before retrying with a fresh instance.
- Put [`bootstrap.readiness`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/bootstrap.md#connect-a-deep-link) in a deep-link plan. Distinguish the first start from a restart with `.booting(attempt:)` and use `Bootstrap.ready` for previews.
- Read `stepCount` for declared steps and `phase.isTerminal` for final outcomes, including skips. Identify [non-fatal failures](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/progress.md#report-non-fatal-failures) during live delivery and replay with `isNonFatalFailure`.
- Start and stop traces using [`BootInstrumentation.intervals`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/diagnostics.md#start-and-stop-a-trace). If bootstrap teardown takes five seconds, Hajime logs one warning naming the outstanding steps.

### Changed

- Runs and readiness waits throw `ExecutionError`. Switch on `.failed`, `.cancelled` and `.dependencyCycle`. [Cancellation reasons](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/scope.md#identify-cancellation) distinguish a reader leaving, explicit cancellation, replacement and scope closure.
- `await boot.cancel()` joins owned work. A replacement `start()` schedules immediately and waits for teardown before executing its first step. Pending readiness waits follow the replacement.
- [`Background`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/bootstrap.md#give-work-a-readiness-budget) gives a group one shared readiness budget. When it expires, the work continues. Later failures stop that group, appear in `nonFatalFailures` and emit release warnings.

### Fixed

- Cancelling after readiness revokes readiness. Step progress reports cancellation when the operation returns, so work still cleaning up remains visible.
- A failing parallel branch cancels siblings waiting on a background budget. Slow trace handlers cannot change whether a failure blocks readiness.
- Direct self-waits report `.dependencyCycle`. [Tasks that outlive a step](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/bootstrap.md#start-independent-work-outside-a-step) can wait or cancel as external callers after the originating closure returns.

### Migration notes

- Pin `2.0.0-beta.5` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/migration.md). Replace `BootPlan` and `BootStep` with `Plan` and `Step`. Use `start()` and `waitUntilReady()` for shared initialization or `Plan.run()` for caller-owned work.
- Move `.nonBlocking(after:)` to `Background(waitingUpTo:)`. Replace `BootSignal` and `.waiting(for:)` with `Resumable`. Its outcome survives restarts. Create a fresh instance for a new request.
- [Review catch clauses](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.5/docs/migration.md#update-cancellation-handling) even when they still compile. Use `error.isCancellation` for typed execution errors and `Hajime.isCancellation(error)` when the error type has been erased.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.5)

## 2.0.0-beta.4

Hajime 2.0 lets an app share launch readiness, run plans for a session and distinguish why a request ended.

### Added

- Give a session or feature its own [`Scope`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/scope.md). Run a plan with `try await session.run("refresh", policy: .reuse) { refresh }` or start a callback operation with `session.begin(_:policy:)`. At sign-out, `await session.cancel()` closes the scope and waits for cleanup.
- [Run independently, replace a match or reuse pending work](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/scope.md#choose-a-policy). Plans match by name. Resumables match separately by name and input type. Replacements wait for the previous work to return.
- Distinguish a caller leaving from [shared work ending](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/scope.md#identify-cancellation). `scope.run` and `operation.value` throw `CancellationError` when the caller stops waiting and `CancellationReason` (`.explicit`, `.replaced` or `.scopeEnded`) when the operation ends. A resumable retains that reason in `.cancelled(let reason)`.
- Run a reusable [`Plan`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/plans.md) with `try await plan.run()`. It waits for all started work, including cancelled parallel branches. Use `.when` on a step or plan to evaluate a condition each time execution reaches it. Skipped steps report `.skipped`.
- Share a callback result with [`Resumable`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/resumable.md). The first reader can initiate a request. A continuation can handle a validated return URL even after relaunch. The [APNs example](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/resumable.md#start-a-request-on-first-use) keeps token availability pending across a failed registration, an app-managed retry and a bootstrap restart.
- Forward a Swift `Result` with `resume(with:)`. Check [`operation.state.isTerminal`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/resumable.md#lifetime-and-cancellation) for a permanent outcome. Cancelled work may still be returning.
- Put [`bootstrap.readiness`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/bootstrap.md#connect-a-deep-link) directly in a deep-link plan. Use `Bootstrap.ready` for previews and `.booting(attempt:)` to distinguish the first start from a restart.
- Read `Bootstrap.stepCount` for declared steps and filter `bootstrap.progress` by `step.phase.isTerminal` for final outcomes. Use `step.isNonFatalFailure` to identify [contained failures](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/progress.md#report-non-fatal-failures) in live events and replay.
- Start and stop [traces](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/diagnostics.md#start-and-stop-a-trace) with `BootInstrumentation.intervals`. Count `.step` starts per `runID` to measure how many steps actually started.
- After five seconds of pending [bootstrap teardown](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/diagnostics.md#investigate-a-stalled-teardown), Hajime logs one warning with the attempt, elapsed time and outstanding step names. Cancellation continues to wait for cleanup.

### Changed

- [`Background`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/bootstrap.md#give-work-a-readiness-budget) lets a bootstrap continue immediately or give a group one shared time budget. Expiry leaves the work running. Later failures stop that group, appear in `nonFatalFailures` and emit release warnings.
- `await boot.cancel()` waits for owned work to return. A replacement `start()` schedules immediately and waits for teardown before running its first step. Pending readiness waiters follow the replacement.

### Fixed

- Submitting an already running standalone operation for replacement leaves the current scope member intact.
- Cancelling after readiness moves the bootstrap to `.cancelled`. [Step progress](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/progress.md) reports cancellation when the operation returns, so a step still cleaning up remains visible.
- A failing parallel branch cancels siblings still waiting on a background budget. A slow trace handler cannot change whether a failure blocks readiness.
- An initialization step that directly waits for its own bootstrap throws `Bootstrap.ReadinessCycle`. [App tasks that outlive a step](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/bootstrap.md#start-independent-work-outside-a-step) can wait or cancel as external callers after the originating closure returns. A resumable waiting on itself or a scoped plan directly reusing itself throws `Hajime.DependencyCycle`.

### Migration notes

- Pin `2.0.0-beta.4` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/migration.md). Rename `BootPlan` and `BootStep` to `Plan` and `Step`. Replace `Bootstrap.run()` with `start()` and `waitUntilReady()` for shared work or `Plan.run()` for caller-owned work.
- Move `.nonBlocking(after:)` to `Background(waitingUpTo:)` and replace `BootSignal` and `.waiting(for:)` with `Resumable`. Its result survives restarts. Create a fresh instance for each new request.
- [Handle cancellation](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/migration.md#update-cancellation-handling) before presenting failures. A cancelled reader can leave a request pending for other callers.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.4)

## 2.0.0-beta.3

Hajime 2.0 lets callers own a plan, share application readiness and manage callback operations across a session.

### Added

- Run a reusable [`Plan`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/plans.md) with `try await plan.run()`. It waits for all started work, including cancelled parallel branches. Use `.when` on a step or plan to evaluate a condition each time execution reaches it. Skipped steps report `.skipped`.
- Share a callback result with [`Resumable`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/resumable.md). The first reader can initiate a request. A continuation can handle a validated return URL even after relaunch. The [APNs example](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/resumable.md#start-a-request-on-first-use) keeps token availability pending across a failed registration, an app-managed retry and a bootstrap restart.
- Start an operation with [`scope.begin(_:policy:)`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/scope.md) without waiting for a reader. Run independently, replace a matching attempt or reuse it while pending. Replacement waits for previous work to return. At sign-out, `await scope.cancel()` closes the scope and waits for cleanup.
- Forward a Swift `Result` with `resume(with:)`. Check [`operation.state.isTerminal`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/resumable.md#lifetime-and-cancellation) for a permanent outcome. Cancelled work may still be returning.
- Put [`bootstrap.readiness`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/bootstrap.md#connect-a-deep-link) directly in a deep-link plan. Use `Bootstrap.ready` for previews and `.booting(attempt:)` to distinguish the first start from a restart.
- Read `Bootstrap.stepCount` for declared steps and filter `bootstrap.progress` by `step.phase.isTerminal` for final outcomes. Use `step.isNonFatalFailure` to identify [contained failures](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/progress.md#report-non-fatal-failures) in live events and replay.
- Start and stop [traces](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/diagnostics.md#start-and-stop-a-trace) with `BootInstrumentation.intervals`. Count `.step` starts per `runID` to measure how many steps actually started.
- After five seconds of pending [bootstrap teardown](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/diagnostics.md#investigate-a-stalled-teardown), Hajime logs one warning with the attempt, elapsed time and outstanding step names. Cancellation continues to wait for cleanup.

### Changed

- [`Background`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/bootstrap.md#give-work-a-readiness-budget) lets a bootstrap continue immediately or give a group one shared time budget. Expiry leaves the work running. Later failures stop that group, appear in `nonFatalFailures` and emit release warnings.
- `await boot.cancel()` waits for owned work to return. A replacement `start()` schedules immediately and waits for teardown before running its first step. Pending readiness waiters follow the replacement.

### Fixed

- Cancelling after readiness moves the bootstrap to `.cancelled`. [Step progress](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/progress.md) reports cancellation when the operation returns, so a step still cleaning up remains visible.
- A failing parallel branch cancels siblings still waiting on a background budget. A slow trace handler cannot change whether a failure blocks readiness.
- An initialization step that directly waits for its own bootstrap throws `Bootstrap.ReadinessCycle`. [App tasks that outlive a step](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/bootstrap.md#start-independent-work-outside-a-step) can wait or cancel as external callers after the originating closure returns. This also applies to `Resumable`.

### Migration notes

- Pin `2.0.0-beta.3` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/migration.md). Rename `BootPlan` and `BootStep` to `Plan` and `Step`. Replace `Bootstrap.run()` with `start()` and `waitUntilReady()` for shared work or `Plan.run()` for caller-owned work.
- Move `.nonBlocking(after:)` to `Background(waitingUpTo:)` and replace `BootSignal` and `.waiting(for:)` with `Resumable`. Its result survives restarts. Create a fresh instance for each new request.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.3)

## 2.0.0-beta.2

Hajime 2.0 lets you run a plan to completion, share application readiness and resume an operation from an external callback.

### Added

- Run a reusable [`Plan`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/plans.md) with `try await plan.run()`. It waits for all started work, including cancelled parallel branches. Use `.when` on a step or plan to evaluate a condition each time execution reaches it. Skipped steps report `.skipped`.
- Share a callback result with [`Resumable`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/resumable.md). The first reader can initiate a request. A continuation can handle a validated return URL even after relaunch. The [APNs example](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/resumable.md#start-a-request-on-first-use) keeps token availability pending across a failed registration, an app-managed retry and a bootstrap restart.
- Put [`bootstrap.readiness`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/bootstrap.md#connect-a-deep-link) directly in a deep-link plan. Use `Bootstrap.ready` for previews and `.booting(attempt:)` to distinguish the first start from a restart.
- Read `Bootstrap.stepCount` for declared steps and filter `bootstrap.progress` by `step.phase.isTerminal` for final outcomes. Use `step.isNonFatalFailure` to identify [contained failures](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/progress.md#report-non-fatal-failures) in live events and replay.
- Start and stop [traces](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/diagnostics.md#start-and-stop-a-trace) with `BootInstrumentation.intervals`. Count `.step` starts per `runID` to measure how many steps actually started.
- After five seconds of pending [bootstrap teardown](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/diagnostics.md#investigate-a-stalled-teardown), Hajime logs one warning with the attempt, elapsed time and outstanding step names. Cancellation continues to wait for cleanup.

### Changed

- [`Background`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/bootstrap.md#give-work-a-readiness-budget) lets a bootstrap continue immediately or give a group one shared time budget. Expiry leaves the work running. Later failures stop that group, appear in `nonFatalFailures` and emit release warnings.
- `await boot.cancel()` waits for owned work to return. A replacement `start()` schedules immediately and waits for teardown before running its first step. Pending readiness waiters follow the replacement.

### Fixed

- Cancelling after readiness moves the bootstrap to `.cancelled`. [Step progress](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/progress.md) reports cancellation when the operation returns, so a step still cleaning up remains visible.
- A failing parallel branch cancels siblings still waiting on a background budget. A slow trace handler cannot change whether a failure blocks readiness.
- An initialization step that directly waits for its own bootstrap throws `Bootstrap.ReadinessCycle`. [App tasks that outlive a step](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/bootstrap.md#start-independent-work-outside-a-step) can wait or cancel as external callers after the originating closure returns. This also applies to `Resumable`.

### Migration notes

- Pin `2.0.0-beta.2` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.2/docs/migration.md). Rename `BootPlan` and `BootStep` to `Plan` and `Step`. Replace `Bootstrap.run()` with `start()` and `waitUntilReady()` for shared work or `Plan.run()` for caller-owned work.
- Move `.nonBlocking(after:)` to `Background(waitingUpTo:)` and replace `BootSignal` and `.waiting(for:)` with `Resumable`. Its result survives restarts. Create a fresh instance for each new request.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.2)

## 2.0.0-beta.1

Hajime 2.0 lets you run a task to completion, share application readiness and resume an operation from an external callback.

> The beta.1 tag moved from [`4ce325c`](https://github.com/mtzaquia/hajime/commit/4ce325c10ea0a428ad1e3eb2fafcc78c9057fdc9). If you already use beta.1, check the revision in `Package.resolved` to identify which build you have.

### Added

- Run a reusable [`Plan`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.1/docs/plans.md) with `try await plan.run()`. It waits for all its work, including cancelled parallel branches. Use `.when` on a step or plan to evaluate a condition each time execution reaches it. Skipped steps report `.skipped`.
- Share one callback result with [`Resumable`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.1/docs/resumable.md). The first reader can initiate a request, and a successful callback can run a continuation. A continuation alone can handle a validated return URL after relaunch. It can wait for readiness even when a boot step delivers the callback.
- Put [`bootstrap.readiness`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.1/docs/bootstrap.md#connect-a-deep-link) directly in a deep-link plan. Use `Bootstrap.ready` for previews and `.booting(attempt:)` to distinguish the first start from a restart.
- Read `Bootstrap.stepCount` for the number of declared steps and filter `bootstrap.progress` with `step.phase.isTerminal` for final outcomes. The [weighted progress example](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.1/docs/progress.md#show-a-progress-bar) shows how to choose percentages in your app.
- Start and stop [traces](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.1/docs/diagnostics.md#start-and-stop-a-trace) with `BootInstrumentation.intervals`. Inspect declared step names and counts when the interval begins.

### Changed

- [`Background`](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.1/docs/bootstrap.md#give-work-a-readiness-budget) lets a bootstrap continue immediately or give a group one shared time budget. After expiry the work continues and can await readiness. Later failures appear in `nonFatalFailures` and emit warnings in release builds.
- `await boot.cancel()` waits for owned work to return. A replacement `start()` schedules immediately and waits for teardown before running its first step. Pending readiness waiters follow the replacement.

### Fixed

- Cancelling after readiness now moves the bootstrap to `.cancelled`. [Step progress](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.1/docs/progress.md) reports cancellation when the operation returns, so a step still cleaning up remains visible.
- A failing parallel branch cancels siblings still waiting on a background budget. A slow trace handler cannot change whether a failure blocks readiness.
- An initialization step that directly waits for its own bootstrap now throws `Bootstrap.ReadinessCycle` instead of hanging.

### Migration notes

- Pin `2.0.0-beta.1` and follow the [1.1 migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.1/docs/migration.md). Rename `BootPlan` and `BootStep` to `Plan` and `Step`. Replace `Bootstrap.run()` with `start()` and `waitUntilReady()` for shared work or `Plan.run()` for caller-owned work.
- Move `.nonBlocking(after:)` to `Background(waitingUpTo:)` and replace `BootSignal` and `.waiting(for:)` with `Resumable`. Its result survives restarts. Create a fresh instance for each new request.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.1)

## Earlier releases

See the [1.1.0](https://github.com/mtzaquia/hajime/releases/tag/v1.1.0) and [1.0.0](https://github.com/mtzaquia/hajime/releases/tag/v1.0.0) release notes.
