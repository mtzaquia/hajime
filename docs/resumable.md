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

This example lets the token delay readiness for two seconds. An unhandled
registration or server failure during that wait fails boot. If registration
should never block initialization, use `Background { … }` with no budget.
After release, failures appear in `boot.nonFatalFailures`.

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

When linking a bank account, a new request opens the bank app. After process
termination, a validated return URL can finish an existing request without
opening the bank app again. Both paths use the same completion plan.

In this example, the app provides `Sendable` request and confirmation values,
plus concurrency-safe services. The app persists a new request before the first read. It
retains one operation per pending request.

```swift
@MainActor
func makeLink(for request: BankRequest, restoring: Bool) -> Resumable<BankConfirmation> {
  @Sendable func finish(_ confirmation: BankConfirmation) -> Plan {
    Plan {
      bootstrap.readiness
      Step("complete") { try await bank.complete(request, confirmation) }
      Step("refresh") { try await accounts.refresh() }
    }
  }

  if restoring {
    return Resumable<BankConfirmation>("bank-linking") { input in
      finish(input)
    }
  }

  return Resumable<BankConfirmation>("bank-linking") {
    Step("authorize") { try await bank.open(request) }
  } resume: { input in
    finish(input)
  }
}
```

Have the request owner consume the result, even if the initiating screen
disappears. For a new request, this read starts authorization. The owner
settles its stored record once. The example treats failures as terminal and
requires a new request to try again.

```swift
@MainActor
func observeLink(_ link: Resumable<BankConfirmation>, for request: BankRequest) {
  Task {
    do {
      let confirmation = try await link.value
      pending.complete(request, confirmation)
    } catch is CancellationError {
      pending.invalidate(request)
    } catch {
      pending.fail(request, error)
    }
  }
}

let linking = makeLink(for: request, restoring: false)
observeLink(linking, for: request)
```

In the URL handler, validate the callback and match it to the pending
request. Deliver it immediately. Put any readiness dependency in `finish`.

```swift
linking.resume(returning: confirmation)
```

The reader receives the confirmation after the refresh succeeds. A callback
failure skips the continuation. A plan failure reaches every reader.

Cancelling a screen's separate reader only stops that wait. To abandon the
request, invalidate the record, then call `await linking.cancel()`. Make
invalidation idempotent and reject further callbacks for that request.
Cancelling the external bank request remains the app's responsibility.

### Restore on cold launch

Validate and claim a matching pending request once before reconstructing
the operation. Ignore unknown, completed and cancelled requests. If the
operation already exists in memory, deliver to that instance instead.

```swift
let restored = makeLink(for: request, restoring: true)
restored.resume(returning: confirmation)
observeLink(restored, for: request)
```

The restored form begins in `.awaitingResume`. Success schedules the
continuation even before the first read. Hajime deduplicates deliveries
only within one instance. The app owns persistence and request matching.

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
  var isUnlocked: Bool { gate == nil }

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
  Step("navigate") { @MainActor in
    try Task.checkCancellation()
    guard bootstrap.isReady, authentication.isUnlocked else { return }
    try await router.openAccount()
  }
}
```

Each lock creates a fresh event. The loop rechecks the gate if the app locks
again while a reader is waking up. Readiness can also change during that wait. Cancel old links on a session
change and enforce access when navigating. See the
[root handler](bootstrap.md#connect-a-deep-link) and [sample](../SampleApp/README.md).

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
A direct self-wait throws `Resumable<Input>.DependencyCycle`. The
[same guard](bootstrap.md#start-independent-work-outside-a-step) applies to
tasks launched inside a step, condition or continuation builder. It expires
when that closure returns.

Keep indirect dependencies acyclic. For example, if boot waits for
`linking.value` and the continuation waits for `bootstrap.readiness`, neither
can finish. Finish initialization independently and let the continuation
wait for it, as in the [bank example](#run-a-continuation-after-confirmation).

Terminal outcomes are permanent. Create a new instance for a new attempt.
