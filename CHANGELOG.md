# Changelog

## 2.0.0-beta.11

Hajime 2 lets the app own a tree of services and short-lived operations, from session startup to a payment that resumes after relaunch.

### Added

- Start a resident with `Hajime.start`. Spawn children for features or sessions. A `Swappable` child replaces the matching execution under its parent. Use `ready()` for one execution or `ready(Session.self)` to follow replacements.
- Return a typed value from an ephemeral. Use `Awaiting` for a callback and `resume(with:)` to accept one answer, even during preparation. After relaunch, the app can validate a saved transaction and resume directly at the continuation.
- Send typed events through the tree. Active ephemerals can intercept callbacks before residents finish startup. Use a request when work needs a reply from a host or SDK.
- Extract reusable steps with `@StepBuilder`. Check conditions at execution time with `.when`, observe skipped steps and identify nonfatal failures in progress.
- Trace live intervals or completed measurements. Filter by definition type with `measurement.execution.is(Session.self)` or by execution ID for one lifetime.

### Changed

- Each execution starts once. Registration and observation use the main actor. Step operations keep their own isolation.
- `Background(waitingUpTo:)` gives a sequence one readiness budget. Expiry lets work continue. Directly nested `Parallel` groups share cancellation.
- State and progress streams belong to one execution and end after teardown. A replacement gets fresh execution and step IDs.

### Fixed

- Stopping a ready resident revokes readiness. Replacement waits for previous background work and child cleanup to return, preventing overlap with the next startup.
- Progress reports cancellation when the operation returns. Failure before a readiness deadline remains fatal even if reporting it takes longer than the budget.

### Migration notes

- Pin `2.0.0-beta.11`. Swift 6.3, iOS 17 and macOS 14 remain the minimum versions.
- Follow the [migration guide from 1.1.0](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.11/docs/migration.md) to move `Bootstrap` and `BootPlan` into a resident, replace `BootSignal` waits and update cancellation handling.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.11)
