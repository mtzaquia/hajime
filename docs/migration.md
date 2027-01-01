# Migrate from 1.1.0 to Hajime 2

In 1.1.0 a `Bootstrap` could run the same plan repeatedly. In Hajime 2 a
`Resident` describes startup and each `Execution` owns one lifetime. Start a
root once. Put work that restarts on sign-in or sign-out in a replaceable child.

[Pin the package](../README.md#install) and keep `import Hajime`. Swift 6.3,
iOS 17 and macOS 14 remain the minimum versions.

## Move the boot plan into a resident

| 1.1.0 | Hajime 2 |
| --- | --- |
| `Bootstrap { … }` or `Bootstrap(plan:)` | Declare `var steps: Startup` on a `Resident`. Call `Hajime.start(Application())` and retain the returned execution. |
| `BootStep("name") { … }` | Use `Step("name") { … }`. Take an optional closure parameter to access the owning execution. |
| Reusable `BootPlan` | Extract a [`@StepBuilder` property or function](plans.md#reuse-steps) returning `Steps<Void>`. |
| `step.nonBlocking()` | Put the step inside `Background { … }`. |
| `step.nonBlocking(after: delay)` | Use `Background(waitingUpTo: delay) { … }`. Expiry lets startup continue while the work runs. |

Hajime reads `steps` on the main actor at registration. Use a builder `if` to
choose declarations then. Use [`.when`](plans.md#choose-when-to-evaluate-a-condition)
on a `Void` step to read state that an earlier step changes. Operations keep
their own isolation.

Keep dependent steps in sequence. Inside `Parallel`, each top-level declaration
in a helper becomes a branch. Directly nested parallel groups share cancellation.
To preserve independent non-blocking steps, give each its own `Background`.
Steps in one background group share a budget and a failure ends that group.

## Replace a run and choose what to await

Using the [quick start's definitions](../README.md#five-minute-start), start
a new `Session` for every sign-in. Each parent owns one active child per
concrete type. Spawning the next session replaces the previous one.

```swift
@MainActor
func switchUser(_ user: String, in app: Execution<Application>) async throws {
    let session = app.spawn(Session(user: user))
    try await session.ready()
}
```

- To observe the active child from a view, read `app[current: Session.self]`.
  It includes initializing children and returns `nil` when the child stops.
- For work that can survive a restart, replace `waitUntilReady()` with
  `let session = try await app[ready: Session.self]`. It waits through absence, failure,
  explicit child stops and replacement until a direct child becomes ready.
  Your app decides when to retry.
- To wait for one attempt, keep the handle from `spawn` and call `session.ready()`.
  Replacement ends that wait with `CancellationReason.replaced`.
- When routing needs several ready residents, [wait for them together](bootstrap.md#wait-for-two-residents)
  with `try await Hajime.ready(app[ready: Session.self], entry[ready: Run.self])`.
- For independent sessions, such as separate windows, give each its own
  [parent or root](ownership.md#replace-a-child).

`start` and `spawn` return after registration. A parent waits for a child's
readiness only when its startup explicitly awaits it.

## Update cancellation and cleanup

Replace `bootstrap.cancel()` with `await execution.stop()`. Stopping revokes
readiness even after successful startup. A replacement waits for the previous
execution's work, including background steps and child cleanup, before starting
its own work. Move teardown into [`onStop(_:)`](ownership.md#stop-and-clean-up).

Cancelling the task that called `Bootstrap.run()` used to cancel boot. Cancelling
a task awaiting `ready()` or `value` now ends only that wait. Have the owner
call `stop()` when the whole operation should end.

Review `catch is CancellationError` sites. Use `CancellationReason.isCancellation(error)`
for both Swift and Hajime cancellation, or inspect the [specific reason](errors.md).
Application failures still propagate as the original error.

## Replace signals according to who supplies the answer

For each `BootSignal` or `.waiting(for:)`, identify who receives the answer
and whether the work must survive cancellation of the caller.

| Situation | Use |
| --- | --- |
| An SDK already exposes an async function that respects task cancellation | Call it directly in the step. The cycle already owns the step. |
| A step delegates a capability to its host | Call `try await owner.request(…)`. Register [a handler](events.md#request-an-answer) on the nearest owner that can fulfill it. A native app can [pass handlers to a shared root](scenarios.md#inject-native-handlers). |
| The feature owns the SDK and its completion | Keep a plain Swift callback or async adapter in the feature. If the host owns presentation, [register a handler](events.md#request-an-answer) there and dismiss in `pending.onStop`. |
| Several readers need the same result even if one reader cancels | Spawn one ephemeral and share its handle. An ordinary `Steps<Output>` body can return the result directly. |
| The app receives a return event and must find the matching operation | Declare `Steps<Output, Event>` on an ephemeral. Match in `Awaiting { … } then: { … }`. Forward events with `app.send(event)` and await `work.value`. |
| Only the latest navigation link should wait through replacement | [Send with `unclaimed: .bufferLatest`](events.md#keep-the-latest-link) through the surviving owner. Return `.handle(when:)` on the receiver for additional readiness requirements. |
| The app might relaunch during that operation | [Restore outstanding operations](scenarios.md#link-an-account) with `spawn(operation, from: .awaiting)` before the root becomes ready. Use the same event path on every launch. |
| A value such as a push token must survive session replacement | Keep it in an app-owned service and answer [availability requests](scenarios.md#other-integrations) from that service. |

[Request handlers](events.md#answer-and-clean-up) accept one answer. A split
ephemeral accepts one matching event at its `Awaiting` boundary. Every spawn
creates a fresh attempt. Passing `from: .awaiting` skips preparation. Deliver
callbacks with `send` alone. It returns `Void` and routing may continue
after the call returns. Plain `send(event)` uses `unclaimed: .discard`.
It can wait for startup, then drops the event if nobody on the route claims it.

In an event handler, return `.handled` or `.passed` for an immediate decision.
Use `.handle { … }` or `.pass { … }` to run work. Inline bodies inherit the
main actor inside `.on`. Move CPU-intensive work to a worker actor or an
explicitly concurrent function. An `Awaiting` matcher returns `.handled(answer)`
or `.passed` synchronously.

When replacing an app-side callback flag, use
[`hasAcceptedAnswer`](scenarios.md#observe-answer-acceptance) on a split
ephemeral. It records acceptance even if preparation later fails.
Keep using `value` for the final result.

## Reconnect observers and timing

- Read `state` and `isReady` on the main actor. A resident starts in
  `.initializing`. Handle `.stopping(outcome)` before the terminal state.
- Read a resident's observable [`startupProgress`](progress.md#track-work) in
  SwiftUI for the latest phase of each step, including ongoing background work.
- Add [`.waiting`](progress.md#recognize-a-request-waiting-for-an-answer) to
  exhaustive switches over `StepProgress.Phase`. A step can return to `.running`
  as soon as the last answer is accepted, before request cleanup. Count
  completed steps by ID and `phase.isTerminal`.
- Subscribe to `stateUpdates` and `progress` on each new execution. Their
  streams end at teardown. Replace `BootProgress.attempt` with `execution.info.id`
  for correlation. Track [`StepProgress.id`](progress.md) within that lifetime.
- Replace `BootInstrumentation` with [`Instrumentation`](diagnostics.md#measure-intervals).
  Filter with `measurement.execution.is(Session.self)` across replacements or
  compare execution IDs for one run. Update switches over timing scopes.
  `Hajime.debug` retains `.off`, `.normal` and `.trace`.
- Review any `name: String` on cycle definitions. It becomes the
  [public diagnostic label](diagnostics.md#name-an-execution). Keep customer
  names, transaction IDs and other private values in separate properties.
