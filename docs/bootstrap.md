# Initialize a cycle

Start the root on the main actor. Constructing it installs the handler before
startup runs. Omit startup to create an immediately ready owner, including
in previews. Omit `events` when an owner has no handlers.

```swift
let app = Hajime.start("app") { _ in
  Parallel {
    loadConfiguration
    restoreSession
  }
  prepareRouter
} events: {
  .on(URL.self) { url in .handled { navigate(to: url) } }
}
```

## Connect a deep link

Keep the root alive at the app boundary. Call `app.send(url)`
from the scene's URL handler. A resident queues matching events until its own startup
succeeds. A pending feature may consume a [callback](events.md) earlier.
Keep access checks, callback validation and navigation in the app.

## Start, wait and stop

Each cycle has one startup. Children can start before their parent is ready.
When replacing a session, the new session and its descendants wait for the old
session’s cleanup. After cleanup a child can help its parent become ready.

```swift
let session = app.spawn(.resident("session"), policy: .replace) { _ in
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

## Start with an existing plan

Use `with:` when a `Plan` describes the entire startup. Pass it immediately
after the name or declaration, before `policy:` and `instrumentation:`.

```swift
let launch = Plan {
  loadConfiguration
  prepareRouter
}
let app = Hajime.start("app", with: launch)

let restore = Plan {
  app.ready
  loadAccount
}
let session = app.spawn(.resident("session"), with: restore, policy: .replace)
try await session.ready()
```

The same form works for independent children and requests with callbacks.
Here `loadProfile` and `openProvider` are plans. The payment can intercept a
reply while startup runs. Completion waits for startup to succeed.

```swift
let account = session.spawn("Account", with: loadProfile)
try await account.ready()
let payment = account.spawn(.ephemeral("payment"), with: openProvider, events: {
  .on(URL.self) { url in
    if let code = provider.confirmation(for: url) {
      return .finish { try await provider.capture(code) }
    }
    return .pass
  }
})
let receipt = try await payment.value
```

`with: restore` has the same effect as `{ _ in restore }`. Startup reports
the plan’s steps under the cycle’s name. The cycle declaration determines
[reuse and replacement](ownership.md#choose-a-policy). Reusing an active
child keeps its original startup.

Use the [builder](#use-the-starting-cycle) to access the starting handle,
combine a plan with other steps or add `Background`. To run work in an
existing cycle without creating a child, [submit a plan](ownership.md#submit-a-plan).

## Wait for a resident

Without a resident argument, `ready` waits for the cycle you call it on.
With a resident argument, it waits for that shared child and follows
replacements until a child is ready. The parent can still be starting.

| Dependency | Direct call | In a plan |
| --- | --- | --- |
| This exact lifetime | `try await session.ready()` | `session.ready` |
| A ready resident under this parent | `let session = try await app.ready(.session)` | `app.ready(.session)` |

Define a name once in the feature that owns it. The inline spelling
`.resident("session")` works everywhere you see `.session` below.

```swift
extension Hajime.Resident {
  static let session = Self("session")
}
```

You can wait before another feature spawns the resident. The call returns
the ready child and never creates one. Use the returned handle for work
that belongs to that lifetime.

```swift
let session = try await app.ready(.session, timeout: .seconds(15))
try await session.submit(refresh).value
```

A plan looks up the resident when it reaches the step on each run. Here
the dashboard depends only on the session. Add `app.ready` as a separate
step if the dashboard also needs the parent to finish startup.

```swift
let prepare = Plan {
  app.ready(.session, timeout: .seconds(15))
  prepareDashboard
}
```

- Only a direct shared resident can satisfy the wait. `app.spawn("session")`
  creates an independent child. Wait on its handle. An ephemeral or grandchild
  with the same name also has no effect on `app.ready(.session)`.
- A replacement during startup keeps the named wait pending. Readers of
  the previous handle receive `.replaced`. Once returned, a handle always
  refers to that particular lifetime.
- A failed startup throws its original error to current and later callers,
  even after cleanup. The parent retains the error until a new attempt
  starts or the parent stops. Calling `app.spawn(.session)` again starts
  fresh under either policy. The old handle still reports its own failure.
- Explicit stop ends pending waits with `.explicit`. Later calls wait for a
  future child. Cancellation leaves no stored failure. Ending the parent
  throws `.scopeEnded` to its named waiters.
- Each wait has one optional timeout covering creation, cleanup of
  predecessors and startup across all replacements. The default is unlimited.
  A zero or negative timeout returns a ready child or throws a known failure
  immediately. If waiting is necessary it throws `Hajime.Timeout`. Cancelling the caller
  throws `CancellationReason.reader`. Both leave shared work running.
- After five seconds a [warning](diagnostics.md#investigate-a-readiness-wait)
  distinguishes a missing resident from one still initializing.

Use the original handle for user-specific operations. A replacement never
inherits [queued events](events.md#when-a-resident-disappears). An app
handler on the original route can still receive them and must check access.

## Use the starting cycle

Every startup builder receives the cycle it is starting.
A root or resident receives a `Hajime.Cycle`. An ephemeral receives a
`Hajime.Ephemeral<Output>` that can [finish from an SDK callback](events.md#finish-a-specific-request).
Use `_ in` to ignore the handle. Omit the whole builder for an empty startup.

```swift
let session = app.spawn(.resident("session"), policy: .replace) { session in
  app.ready
  Step("restore") {
    try await session.submit(restore).value
  }
  Step("start-profile") { @MainActor in
    let profile = session.spawn(.resident("profile")) { _ in
      loadProfile
      configureSDK
    }
    try await profile.ready()
  }
}
```

The session runs the `restore` plan first. Only then does it create the
profile and wait for the SDK to be configured. The profile must be able
to start without waiting for the session in turn.

Keep the root returned by `Hajime.start`. Its startup parameter is a separate
handle to the same state and children. Capturing that parameter in a step
allows the returned root to deinitialize and cancel its work. Use the
returned handle for identity comparisons and long-term ownership.
See the [launch lock](scenarios.md#hold-the-whole-launch-behind-a-lock).

## Spawn a child inside a step

`cycle.spawn(…)` creates or reuses a child immediately and returns its
handle. If creation depends on earlier work, call it inside a `Step`.
For example, a restored account needs a session that outlives the step.
A signed-out launch can proceed directly to navigation.

```swift
let app = Hajime.start("app") { app in
  Step("restore-session") { @MainActor in
    guard let userID = try await restoreUserID() else { return }
    try Task.checkCancellation()
    let session = app.spawn(.resident("session")) { _ in
      loadProfile(for: userID)
      configureSDK
    }
    try await session.ready()
  }
  prepareNavigation
}
```

The parent owns the new child. The explicit wait makes navigation depend
on that session’s readiness. Omit the wait for an independent child.
Each call applies the [matching policy](ownership.md#choose-a-policy).
Skipping the enclosing step skips creation and registration.

| Dependency | Inside a step | In a builder |
| --- | --- | --- |
| This child's initialization | `try await child.ready()` | `child.ready` |
| A ready session across replacements | `try await app.ready(.session)` | `app.ready(.session)` |
| This void callback through teardown | `try await gate.value` | `gate.wait` |

If a callback can arrive before a plan runs, register the child first.
For a payment or other result, [read the value inside a step](plans.md#spawn-from-a-plan).
When work only needs to run concurrently or continue after readiness,
use [`Parallel` and `Background`](#give-work-a-readiness-budget) directly.

## Start independent work outside a step

A cycle cannot await its own completion. A required startup step cannot wait
for its own readiness, even through a call like `app.ready(.session)`
inside the session’s startup. These direct waits throw `Hajime.DependencyCycle`.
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
`.cancelled` are terminal. Failure and cancellation can be visible before
cleanup returns. On success, [`onStop`](ownership.md#clean-up-on-stop) receives
`.finished` while observers still see `.finishing` until cleanup returns.

Use `isReady` to inspect successful initialization while the cycle is active.
Use [progress](progress.md) for step details and [diagnostics](diagnostics.md)
for timings. Neither substitutes for awaiting readiness.

## Give work a readiness budget

`Background` lets a cycle continue its required sequence while it still
owns a group of operations. It changes how long initialization waits. It
does not extend the app’s execution time in the operating system.

```swift
let boot = Hajime.start("app") { _ in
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
let boot = Hajime.start("app") { _ in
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
let boot = Hajime.start("app") { _ in
  Background { refreshConfiguration }
  Background { registerPushNotifications }
  Background { preloadImages }
}
```

For a collection of steps, the same builder can declare one group per step.

```swift
let boot = Hajime.start("app") { _ in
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
