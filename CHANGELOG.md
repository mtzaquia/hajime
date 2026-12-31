# Changelog

## Unreleased

- Use `perform` for async work or an SDK callback owned by one caller and its cycle. Both forms share replacement keys and join the previous operation's cleanup.
- Delegate capabilities with `request(input)`. Handlers receive the reply alone, the input and reply, or the provider, input and reply. Store callback executions as `Reply<Answer>`.
- Caller cancellation now reports `.reader` to both interaction cleanup and the caller. A later owner stop or replacement preserves the first accepted withdrawal.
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
