# Changelog

## Unreleased

### Added

- Run [scoped plans](docs/scope.md#run-a-plan) with `try await scope.run("refresh", policy: .reuse) { refresh }`. The scope owns execution. Concurrent callers can share work or replace it without an external callback.

### Changed

- [Operation cancellation](docs/scope.md#identify-cancellation) throws `CancellationReason` (`.explicit`, `.replaced` or `.scopeEnded`). A resumable keeps that reason in `.cancelled(let reason)`. Cancelling just a reader still throws Swift’s `CancellationError`.
- Scoped plans and resumables report direct self-waits with `Hajime.DependencyCycle`. See the [migration notes](docs/migration.md#update-cancellation-handling).

### Fixed

- Submitting an already running standalone operation for replacement leaves the current scope member intact.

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
