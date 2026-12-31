# Changelog

## Unreleased

- Cleanup that waits on its own replacement now throws `DependencyCycle`. Stopping that replacement requests cancellation without waiting on the caller.
- A step cancelled while evaluating `.when` reports `.cancelled` even if the predicate returns `false`.
- Each parent has one active direct child per concrete type. Spawning another replaces it. Separate roots remain independent. Use `parent[Child.self]` for lookup and `parent.ready(Session.self)` for resident readiness. This removes `Swappable`, `ByType` and ID-based lookup and waits.
- Restoring with `from: .awaiting` starts a fresh execution and skips preparation, even when the previous child is still active. Deliver callbacks to a live operation with `send`.
- Cancelling a pending request reports `.reader` to the caller and the registered handler's cleanup. The first accepted withdrawal wins if cancellation races session replacement.
- Observe `execution.hasAcceptedAnswer` on split ephemerals. The first accepted answer sets it immediately, even during preparation. It survives failure, cancellation and cleanup.

## 2.0.0-beta.12

Hajime 2 lets the app own a tree of services and short-lived operations, from session startup to a payment that resumes after relaunch.

### Added

- Start a resident with `Hajime.start`. Spawn children for features or sessions. A `Swappable` child replaces the matching execution under its parent. Use `ready()` for one execution or `ready(Session.self)` to follow replacements.
- Return a typed value from an ephemeral. Match a callback in `Awaiting { … } then: { … }`. Restore pending operations with `spawn(operation, from: .awaiting)` before root readiness. Use the same `app.send(url)` on cold and warm launches.
- Send typed events through the tree. A new matcher sees older queued events of its type before later events sent through the same root. Use a request when work needs a reply from a host or SDK.
- Extract reusable steps with `@StepBuilder`. Check conditions at execution time with `.when`, observe skipped steps and identify nonfatal failures in progress.
- Label executions with `Cycle.name` and trace live intervals or completed measurements. Filter by definition type with `measurement.execution.is(Session.self)` or by execution ID for one lifetime.

### Changed

- Each execution starts once. Registration and observation use the main actor. Step operations keep their own isolation.
- `Background(waitingUpTo:)` gives a sequence one readiness budget. Expiry lets work continue. Directly nested `Parallel` groups share cancellation.
- State and progress streams belong to one execution and end after teardown. A replacement gets fresh execution and step IDs.

### Fixed

- Stopping a ready resident revokes readiness. Replacement waits for previous background work and child cleanup to return, preventing overlap with the next startup.
- Progress reports cancellation when the operation returns. Failure before a readiness deadline remains fatal even if reporting it takes longer than the budget.

### Migration notes

- Pin `2.0.0-beta.12`. Swift 6.3, iOS 17 and macOS 14 remain the minimum versions.
- Review existing `name: String` properties on cycle definitions. Logs, signposts and measurements use this public label. Keep private data out of names.
- Follow the [migration guide from 1.1.0](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.12/docs/migration.md) to move `Bootstrap` and `BootPlan` into a resident, replace `BootSignal` waits and update cancellation handling.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.12)
