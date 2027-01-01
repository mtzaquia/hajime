# Changelog

## Unreleased

- Inline `.handle { … }` and `.pass { … }` bodies now inherit the main actor inside `.on`. Explicit actor isolation still works. Conditional `.handle(when:)` bodies remain main-actor isolated.
- Add the nonterminal `.waiting` phase for steps awaiting a request answer after setup. **Breaking change** for exhaustive switches over `StepProgress.Phase`. After a background budget expires, `.continuing` takes precedence.
- Fix a stale `.waiting` phase in `startupProgress` and `progress` replay immediately after the last request answer is accepted.
- Add `send(_:unclaimed:)`. Use `.bufferLatest` to keep the newest unclaimed event per sender and exact type across receiver startup, failure and replacement. Plain `send(event)` uses `.discard` and keeps its existing routing behavior.
- Return `.handle(when: app[ready: Session.self]) { owner, session in … }` to claim a pending event when the receiver and its dependencies are ready together.
- Rename the immediate `.pass` decision to `.passed` in both `.on` and `Awaiting`. Use `.handle { … }` for owned work. The immediate `.handled`, matcher `.handled(answer)` and delayed `.pass { … }` keep their names.
- Read a resident's observable `startupProgress` in SwiftUI for the latest phase of each step, including background work that continues after readiness.
- Wait for several residents with `try await Hajime.ready(app[ready: Session.self], entry[ready: Run.self])`. All dependencies must be ready together, even across separate roots. One optional timeout covers the whole group.
- Use `try await app[ready: Session.self]` to wait for a ready direct resident through failed attempts, stops and replacements. An optional `timeout:` covers the whole wait. `session.ready()` still reports the outcome of that attempt.
- Use `app[current: Session.self]` for immediate, observable lookup of a resident or ephemeral. The labelled subscripts replace `app[Session.self]` and `app.ready(Session.self)`.

## 2.0.0-beta.13

Hajime 2 coordinates app startup, signed-in sessions and temporary operations that intercept app events.

### Added

- Start a `Resident` with `Hajime.start`. Spawn a child resident for a service that stays ready or an `Ephemeral` for work that finishes with a value.
- Forward app events with `send`. A temporary operation can intercept a matching callback in `Awaiting` before ordinary handlers run. Observe `hasAcceptedAnswer` for receipt and await `value` for completion.
- Restore a saved operation with `spawn(operation, from: .awaiting)` before root readiness. Use the same event path for cold and warm returns. The app supplies persistence and callback validation.
- Delegate an interaction with `request`. The nearest registered handler answers. A native app can [supply handlers to shared orchestration](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.13/docs/scenarios.md#inject-native-handlers).
- Reuse steps with `@StepBuilder`, check conditions at execution time with `.when` and distinguish skipped steps and nonfatal failures in progress.
- Follow state and progress per execution. Trace live intervals or completed measurements by definition type, execution ID or parent ID.

### Changed

- Each execution starts once. A parent owns one active child per concrete type. Spawning that type again replaces the child and waits for its subtree to finish cleanup before starting new work.
- Use `session.ready()` for a specific attempt or `app.ready(Session.self)` to follow replacements. Cancelling a reader leaves the execution alive. Cancelling a pending request withdraws it and waits for cleanup.
- Group independent work with `Parallel`. In resident startup, `Background(waitingUpTo:)` lets a sequence continue running after its readiness budget expires.

### Fixed

- Stopping a ready resident revokes readiness and joins background work. Cleanup that would wait on its own replacement detects the dependency cycle.
- A step cancelled while its condition is suspended reports cancellation even when the condition returns false.
- A failure before a readiness deadline remains fatal even when reporting or sibling cleanup crosses the deadline.

### Migration notes

- Pin `2.0.0-beta.13`. The minimum versions remain Swift 6.3, iOS 17 and macOS 14.
- Move `Bootstrap` and `BootPlan` into a resident’s `Startup`. Replace `BootSignal` according to who supplies the answer. See the [migration guide from 1.1.0](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.13/docs/migration.md).
- Replace `bootstrap.cancel()` with `await execution.stop()` to join teardown. Use `CancellationReason.isCancellation(error)` to recognize both Swift and Hajime cancellation.

[Full changelog](https://github.com/mtzaquia/hajime/compare/v1.1.0...v2.0.0-beta.13)
