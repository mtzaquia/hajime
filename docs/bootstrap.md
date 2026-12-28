# Initialize a cycle

Start the root on the main actor. Constructing it installs the handler before
startup runs. Omit startup to create an immediately ready owner, including
in previews. Use `Never.self` when the tree has no events.

```swift
let app = Hajime.start("app", events: AppEvent.self) {
  Parallel {
    loadConfiguration
    restoreSession
  }
  prepareRouter
} onEvent: { event in
  switch event {
  case .openURL(let url): return .handled { navigate(to: url) }
  default: return .pass
  }
}
```

## Connect a deep link

Keep the root alive at the app boundary. Call `app.send(.openURL(url))`
from the scene's URL handler. A resident queues events until its own startup
succeeds. A pending feature may consume a [callback](events.md) earlier.
Keep access checks, callback validation and navigation in the app.

## Start, wait and stop

Each cycle has one startup. A child starts independently of its parent.
Declare dependencies only where required.

```swift
let session = app.spawn(.resident("session"), policy: .replace) {
  app.ready
  loadAccount
}

try await session.ready()
await session.stop()
```

Use `session.ready` as a step or call it directly. Cancelling the waiter
leaves the cycle alive. A stopped handle cannot reopen. A new session gets
fresh state, progress identities and a new queue. Replacing a matching child
waits for cooperative cleanup. See [ownership](ownership.md).

To retry a failed root, await its stop, create another root from the same factory
and update the app's retained handle. Existing waiters stay with their original
owner. An app that needs to stay responsive while retrying services can keep an
empty root and replace a resident services child. The [sample](../SampleApp/README.md)
uses this arrangement to keep an unlock alive through a services restart.

### Start independent work outside a step

A cycle cannot await its own completion. A required startup step cannot wait
for its own readiness. These direct waits throw `Hajime.DependencyCycle`.
A task created inside a step inherits its guard until that closure returns.
For a longer lifetime, start work on the owner from outside the step.
Keep indirect dependencies acyclic. A released background group may wait
for its own cycle's readiness.

## Observe initialization

Read `cycle.state` from SwiftUI or iterate `cycle.stateUpdates` for the current
phase and subsequent transitions. The stream ends at a terminal state.
A cycle with startup begins in `.initializing`. Success moves it to `.ready`.
An ephemeral that accepts a callback enters `.finishing` even if startup is
pending. Its `.value` is published after teardown. `.finished`, `.failed` and
`.cancelled` are terminal. Cancellation can precede cleanup.

Use `isReady` to inspect successful initialization while the cycle is active.
Use [progress](progress.md) for step details and [diagnostics](diagnostics.md)
for timings. Neither substitutes for awaiting readiness.

## Give work a readiness budget

`Background` lets a cycle continue its required sequence while it still
owns a group of operations. It changes how long initialization waits. It
does not extend the app’s execution time in the operating system.

```swift
let boot = Hajime.start("app", events: Never.self) {
  Background {
    Step("warm-cache", priority: .utility) { try await cache.warm() }
  }
  Background(waitingUpTo: .milliseconds(300)) {
    Step("download") { try await updates.download() }
    Step("apply") { try await updates.apply() }
  }
  Step("routing") { try await router.prepare() }
}
```

The cache group releases immediately. Download and apply share **one**
300 ms budget, including scheduling, conditions and waits for [callbacks](events.md).
Routing can begin when the group finishes or the budget expires, whichever
comes first. Apply still waits for download. Expiry never restarts or cancels
the operation. A busy executor can start the first
operation after release. Zero and negative durations release
immediately.

### Share a budget or give each branch its own

A `Parallel` inside one `Background` shares that group’s deadline. To give
each branch a separate deadline, reverse the nesting.

```swift
let boot = Hajime.start("app", events: Never.self) {
  Parallel {
    Background(waitingUpTo: .milliseconds(600)) { loadProfile }
    Background(waitingUpTo: .milliseconds(250)) { refreshSettings }
  }
  prepareRouting
}
```

Both branches must finish or release before routing. Inside each group,
use ordinary steps, plans and parallel groups. Nested `Background` declarations
and `Background` inside `Plan` are compile-time errors.

### Isolate independent failures

One `Background { Parallel { … } }` shares a failure boundary. A failed
branch requests cancellation of its unfinished siblings even after release.
Give each independent operation its own immediately released group when it
should keep running if another operation fails.

```swift
let boot = Hajime.start("app", events: Never.self) {
  Background { refreshConfiguration }
  Background { registerPushNotifications }
  Background { preloadImages }
}
```

For a collection of steps, the same builder can declare one group per step.

```swift
let boot = Hajime.start("app", events: Never.self) {
  for step in [refreshConfiguration, registerPushNotifications, preloadImages] {
    Background { step }
  }
}
```

Each group above can run concurrently. All three still participate in teardown.
With a positive budget, an error before release can still fail the entire boot.

### Follow the outcome

- **Before release**, an unhandled error fails initialization.
- **After release**, an error stops that group and cancels its unfinished
  parallel siblings. This leaves the rest of initialization unaffected. Inspect
  `boot.nonFatalFailures` for the original error, step ID, name and attempt.
  This is a snapshot. Subscribe to `boot.progress` for live step failures.
  Use `step.isNonFatalFailure` to identify
  [contained failures](progress.md#report-non-fatal-failures) on each event.
  Release builds log the step name, attempt and error type.
- **On cancellation or replacement**, every group receives cancellation.
  `await boot.stop()` and replacement startup both wait for owned
  work to return. A step waiting for a shared result relinquishes its wait.
  The child’s owner can cancel the operation separately. A step reports `.cancelled` only after it returns.

Swift’s `CancellationError` and Hajime’s [`CancellationReason`](errors.md#identify-cancellation)
both count as cancellation. Before release this cancels boot. Readiness
waiters can inspect the cancellation cause in the cycle state.
If a step propagates another task’s `.reader` cancellation, the attempt reports `.explicit`.
After release it ends the group without adding a non-fatal failure.

[Progress](progress.md) reports `.continuing` for active steps at release and
for later steps when they start in the released group. The [timing
intervals](diagnostics.md#interpret-a-measurement) distinguish the group’s full duration from
time spent delaying readiness.
