# Resume work from a callback

A `Resumable<Input>` owns one operation that needs an external result. It can
run a plan to request the input and another to handle it. Either plan can be
omitted. Use `try await operation.value` to wait for the **whole operation**.

| Who starts the request? | Who handles success? | Example |
| --- | --- | --- |
| First reader | Each reader | [Push registration](#start-a-request-on-first-use) |
| First reader | One shared continuation | [Bank linking](#run-a-continuation-after-confirmation) |
| Another process or an earlier launch | One shared continuation | [Cold callback](#restore-on-cold-launch) |
| Another component | Each reader | [Approval](#wait-for-an-event) |

## Start a request on first use

Keep one instance for as long as readers should share its outcome. Here the
app delegate and the bootstrap share the first registration for this process.

```swift
let token = Resumable<Data>("first-push-token") {
  Step("register") { @MainActor in
    UIApplication.shared.registerForRemoteNotifications()
  }
}

let boot = Bootstrap {
  Background(waitingUpTo: .seconds(2)) {
    Step("associate-device") {
      let value = try await token.value
      try await server.register(value)
    }
  }
}
```

Deliver the delegate result synchronously.

```swift
func application(
  _ application: UIApplication,
  didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
) {
  token.resume(returning: deviceToken)
}

func application(
  _ application: UIApplication,
  didFailToRegisterForRemoteNotificationsWithError error: any Error
) {
  token.resume(throwing: error)
}
```

The first read of `token.value` starts registration. If the callback arrives early, Hajime
buffers it until the initial plan succeeds. An initial failure takes precedence.
The first callback wins, even if a duplicate reports a different outcome.

Boot replacement cancels the association step’s wait. Registration continues
and the replacement can await the same value. Later token rotations and retries
need a fresh instance or a service that publishes updates over time.

## Run a continuation after confirmation

A bank-linking operation can open another app and finish after a return URL.
The app creates a request, persists its correlation data and retains this
instance before the first read.

```swift
let linking = Resumable<BankConfirmation>("bank-linking") {
  Step("authorize") { try await bank.open(request) }
} resume: { confirmation in
  bootstrap.readiness
  Step("complete") { try await bank.complete(request, confirmation) }
  Step("refresh") { try await accounts.refresh() }
}

let reader = Task { try await linking.value }
```

In the app’s URL handler, validate the callback and match it to the pending
request. Deliver it immediately. Put any readiness dependency in the
continuation so the callback can arrive during startup.

```swift
linking.resume(returning: confirmation)
```

The reader receives the confirmation only after the account refresh finishes.
If any step fails, all readers receive the error. A callback failure skips
the continuation entirely.

To dismiss one screen, call `reader.cancel()`. To abandon the request,
invalidate its stored record and call `await linking.cancel()`. That stops
Hajime from accepting a later success. Any cancellation of the external bank
request is up to the app.

### Restore on cold launch

After process termination, use the app’s pending request to reconstruct just
the continuation. Share the steps with the warm path through a `Plan` or a
function that builds one.

```swift
let restored = Resumable<BankConfirmation>("bank-linking") { confirmation in
  bootstrap.readiness
  Step("complete") { try await bank.complete(request, confirmation) }
  Step("refresh") { try await accounts.refresh() }
}

restored.resume(returning: confirmation)
```

This form begins in `.awaitingResume`. Delivery schedules its continuation even
without readers. Keep the instance to observe its outcome or cancel it.

The app owns persistence, authorization checks and request matching.
Claim a pending request once before restoring it. Ignore unmatched callbacks.
Invalidate the record on explicit cancellation and after completion.
Hajime only deduplicates deliveries to the same instance.

## Wait for an event

When another component owns both initiation and handling, omit both plans.
A `Resumable<Void>` can appear directly in a plan, parallel group, bootstrap
or background group. Hajime records one step named after the event.

```swift
let accepted = Resumable<Void>("terms-accepted")
let onboarding = Plan {
  accepted
  Step("continue") { try await account.finishOnboarding() }
}
```

The acceptance button calls `accepted.resume()`. This works even before
`onboarding.run()` starts. For a payload such as `Bool` or `Data`, read
`.value` in the step that consumes it.

## Reuse a plan across locks

A declaration captures its instance when the builder runs. For a requirement
that can close again, let a service own the current event. Expose a stable
step that looks up the event when execution reaches it.

```swift
@MainActor
final class Authentication {
  private var gate: Resumable<Void>?

  var unlocked: Step {
    Step("unlock") { @MainActor in
      while let gate = self.gate { try await gate.value }
    }
  }

  func lock() {
    if gate == nil { gate = Resumable<Void>("unlock") }
  }

  func didAuthenticate() {
    let previous = gate
    gate = nil
    previous?.resume()
  }
}
```

```swift
let openAccount = Plan {
  bootstrap.readiness
  authentication.unlocked
  Step("navigate") { @MainActor in try await router.openAccount() }
}
```

Each lock creates a fresh event. The loop rechecks the gate if the app locks
again while a reader is waking up. The router still needs to enforce access at
the point of navigation. See the [sample](../SampleApp/README.md).

## Lifetime and cancellation

| State | Meaning |
| --- | --- |
| `.idle` | The optional initial plan is waiting for its first reader. |
| `.running` | The initial plan is executing. |
| `.awaitingResume` | The operation needs input. Instances without an initial plan start here. |
| `.resuming` | The continuation is being built or executed. |
| `.completed` | All work succeeded. Future readers receive the input. |
| `.failed(let failure)` | A callback or plan failed. Future readers receive `failure.error`. |
| `.cancelled` | Readers receive `CancellationError`. Teardown can still be in progress. |

Reading `state` in SwiftUI observes the lifecycle without initiating work.
Cancelling a reader removes only its own wait, even when it is the last one.
Use `await operation.cancel()` to end the shared operation, unblock readers
and join any executing plan. Teardown is cooperative. Cancelling an operation
from one of its own steps only requests cancellation to avoid waiting on itself.
A direct self-wait throws `Resumable<Input>.DependencyCycle`.

Keep indirect dependencies acyclic. For example, if boot waits for
`linking.value` and the continuation waits for `bootstrap.readiness`, neither
can finish. Finish initialization independently and let the continuation
wait for it, as in the [bank example](#run-a-continuation-after-confirmation).

Terminal outcomes are permanent. Create a new instance for a new attempt.
