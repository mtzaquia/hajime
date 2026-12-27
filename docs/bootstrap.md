# Readiness and deep links

A `Bootstrap` is ready when the current attempt has successfully finished its
required initialization. The application owns the coordinator. Keep one
instance for the lifetime of the services it prepares. Use [a plan](plans.md)
for independent work that should stop when its caller cancels.

Session restoration can run before boot when its result determines whether
to sign in or initialize services. See the [launch plan](scope.md#run-a-plan).
Keep access policy and route waiting in the app. If a navigation resolver
already queues links through a lock, it can wait on `boot.waitUntilReady()`
and retain its own queue and unlock rules.

## Connect a deep link

Start initialization from the app’s launch path. Install the URL handler on a
stable view at the root of the scene so it can receive a link while the splash
screen is visible. Both paths use the same coordinator.

```swift
struct RootView: View {
  let bootstrap: Bootstrap
  let authentication: Authentication
  let router: Router
  let sessionID: UUID

  @State private var navigation: Task<Void, Never>?

  var body: some View {
    AppShell(router: router)
      .task {
        if case .idle = bootstrap.state { bootstrap.start() }
      }
      .onChange(of: sessionID) { navigation?.cancel() }
      .onDisappear { navigation?.cancel() }
      .onOpenURL { url in
        guard url.scheme == "example", url.host == "account" else { return }
        navigation?.cancel()
        let openAccount = Plan {
          bootstrap.readiness
          authentication.unlocked
          Step("navigate") { @MainActor in
            try Task.checkCancellation()
            guard bootstrap.isReady, authentication.isUnlocked else { return }
            try await router.openAccount()
          }
        }
        navigation = Task {
          do {
            try await openAccount.run()
          } catch is Hajime.DependencyCycle {
            assertionFailure("Account link waited for itself")
          } catch {
            guard !Hajime.isCancellation(error) else { return }
            router.presentFailure(error)
          }
        }
      }
  }
}
```

The example uses app-defined services. On cold launch the link can arrive
before `start()`. Its plan waits for initialization. On warm launch the same
step succeeds immediately. Unlocking is a separate application requirement.
The [authentication service](resumable.md#reuse-a-plan-across-locks) owns the current unlock event.
Locking again leaves initialization intact. If your router also needs a mounted
navigation view, let the router queue navigation until that view is available.

This example lets the latest account URL supersede earlier ones. The app
changes `sessionID` when the account changes. A replacement or cancellation
can revoke readiness while the plan waits for unlock. Recheck access and
readiness when navigating, including inside the router if it suspends.
This example drops a link that can no longer open. The
[sample](../SampleApp/README.md#route-an-account-link) also cancels pending
navigation on an explicit restart. A link can still start an idle bootstrap.

If initialization needs a [callback](resumable.md#run-a-continuation-after-confirmation),
deliver it directly to the waiting operation. Waiting for readiness first would form a cycle.
Hajime throws `Hajime.DependencyCycle` for direct self-waits inside the
current initialization, including through a nested plan. A background group
can wait for readiness once it has released its budget. An independently
owned `Resumable` may receive a callback from a boot step and await readiness
in its continuation, provided boot can finish without that result.
Hajime cannot infer indirect dependencies between services.

## Start, wait and stop

| Call | Effect |
| --- | --- |
| `boot.start()` | Schedules a new attempt. The previous attempt receives cancellation and all its work must return before the new plan begins. |
| `try await boot.waitUntilReady()` | Waits for the current attempt or the first start. Pending waiters follow a replacement. Cancelling one waiter leaves the run and other waiters alone. |
| `await boot.cancel()` | Revokes readiness immediately, cancels pending waiters and joins the captured attempt, including background work and any prior teardown. A failed state retains its error. |
| `Bootstrap.ready` | Creates a fresh, already-ready coordinator for a preview or test. |

Cancellation is cooperative. A step that ignores it can delay teardown and
replacement indefinitely. Call `cancel()` from outside the coordinator to await
teardown. A call inside its own step requests cancellation and returns to let
the step finish. A superseded step cannot cancel its replacement. Releasing
the coordinator also requests cancellation. A [slow teardown warning](diagnostics.md#investigate-a-stalled-teardown)
helps identify work delaying sign-out or a restart.

`waitUntilReady()` throws the original initialization error. Cancelling the
bootstrap delivers `CancellationReason.explicit` to pending waiters.
Cancelling one waiter delivers `CancellationReason.reader` to that task.
See [execution errors](errors.md). Call `start()` explicitly to retry.
An idle coordinator waits indefinitely for its first start.

### Start independent work outside a step

A task created with `Task { … }` inside a step can run before the step returns.
While the originating closure is active, the task shares its self-wait guard.
For example, calling `waitUntilReady()` from there can throw `Hajime.DependencyCycle`.
Calling `cancel()` from that context requests cancellation without joining.
This protects structured children and nested plans that must finish before
initialization can complete.

The guard expires when the originating operation or condition returns.
A surviving app task can then wait for or cancel the current attempt,
even after a restart.

For predictable ordering, start independent navigation from the
[URL handler](#connect-a-deep-link). Use `Background` for work that belongs to
the attempt and needs to continue after readiness.

## Observe initialization

Read `boot.state` in SwiftUI or iterate `boot.stateUpdates` for the current
snapshot followed by ordered transitions. Equality distinguishes boot attempt
numbers and ignores failure payloads. Read `failure.error` to inspect a failure.
Each subscription buffers transitions until consumed and ends when the
coordinator is released. Iterate in a view's `.task` so leaving the view
cancels the subscription and leaves initialization running.

```swift
switch boot.state {
case .idle, .booting(attempt: 1):
  SplashScreen()
case .booting, .ready:
  AppShell()
case .failed(let failure):
  RetryScreen(error: failure.error, retry: boot.start)
case .cancelled:
  SignedOutScreen()
}
```

Each start increments the attempt, including retries. The example keeps the
shell visible during later attempts. Always check session and authorization
requirements before showing protected data. `isReady` means the current state
is `.ready`. A later start or cancellation cannot recall work that has already
passed a readiness check.

Use [progress](progress.md) for a timeline of individual steps.

## Give work a readiness budget

`Background` lets a bootstrap continue its required sequence while it still
owns a group of operations. It changes how long initialization waits. It
does not extend the app’s execution time in the operating system.

```swift
let boot = Bootstrap {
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
300 ms budget, including scheduling, conditions and waits for [callbacks](resumable.md).
Routing can begin when the group finishes or the budget expires, whichever
comes first. Apply still waits for download. Expiry never restarts or cancels
the operation. A busy executor can start the first
operation after release. Zero and negative durations release
immediately.

### Share a budget or give each branch its own

A `Parallel` inside one `Background` shares that group’s deadline. To give
each branch a separate deadline, reverse the nesting.

```swift
let boot = Bootstrap {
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
let boot = Bootstrap {
  Background { refreshConfiguration }
  Background { registerPushNotifications }
  Background { preloadImages }
}
```

For a collection of steps, the same builder can declare one group per step.

```swift
let boot = Bootstrap {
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
  The list resets on the next start. Use `step.isNonFatalFailure` to identify
  [contained failures](progress.md#report-non-fatal-failures) on each event.
  Release builds log the step name, attempt and error type.
- **On cancellation or replacement**, every group receives cancellation.
  `await boot.cancel()` and the next attempt’s first step both wait for owned
  work to return. A step waiting for a shared resumable relinquishes its wait.
  The resumable’s owner can cancel the operation separately. A step reports `.cancelled` only after it returns.

Swift’s `CancellationError` and Hajime’s [`CancellationReason`](errors.md#identify-cancellation)
both count as cancellation. Before release this cancels boot. Readiness
waiters receive the attempt’s cancellation reason, including on a later read.
If a step propagates another task’s `.reader` cancellation, the attempt reports `.explicit`.
After release it ends the group without adding a non-fatal failure.

[Progress](progress.md) reports `.continuing` for active steps at release and
for later steps when they start in the released group. The [timing
intervals](diagnostics.md#interpret-a-measurement) distinguish the group’s full duration from
time spent delaying readiness.
