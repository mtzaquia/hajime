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

By default, the first reader starts the initial plan. To start from a
synchronous handler or cancel several operations at sign-out, use a
[`Scope`](scope.md). Standalone operations keep their existing
lifetime.

## Start a request on first use

For push notifications, wait until **a token is available**. A registration
attempt can fail while that wait is still useful. Keep one `PushRegistration`
in memory for the process and share it between the app delegate and bootstrap.

```swift
@MainActor
final class PushRegistration {
  private(set) var token: Data?
  private var retryPending = false

  let availability = Resumable<Void>("push-available") {
    Step("register") { @MainActor in
      UIApplication.shared.registerForRemoteNotifications()
    }
  }

  func registered(_ token: Data) {
    self.token = token
    retryPending = false
    availability.resume()
  }

  func registrationFailed() {
    retryPending = true
  }

  func retryIfNeeded() {
    guard retryPending else { return }
    retryPending = false
    UIApplication.shared.registerForRemoteNotifications()
  }
}
```

Pass the same `push` instance to both delegate callbacks. This example treats
a failed attempt as recoverable. The app decides when to call
`push.retryIfNeeded()`, for example when connectivity returns.

```swift
func application(
  _ application: UIApplication,
  didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
) {
  push.registered(deviceToken)
}

func application(
  _ application: UIApplication,
  didFailToRegisterForRemoteNotificationsWithError error: any Error
) {
  push.registrationFailed()
}
```

Put `push.availability` directly in the bootstrap. The first wait starts
registration. Storing the token **before** calling `resume()` means every
reader can access it as soon as the wait ends.

```swift
let boot = Bootstrap {
  Background {
    push.availability
    Step("associate-device") { @MainActor in
      guard let token = push.token else { return }
      try await server.register(token)
    }
  }
}
```

- **Failure followed by success.** A transient failure leaves the wait
  pending. A later successful registration releases it. Hajime never retries
  automatically. Use `resume(throwing:)` only to end the whole operation
  permanently. Without success, terminal failure or cancellation, the wait
  stays pending. `Background` lets the app become ready in the meantime.
- **Restart while waiting.** Restarting cancels the old bootstrap's wait.
  The new attempt joins the same pending operation. It neither initiates
  another registration nor loses a success delivered between attempts.
- **Token rotation.** Later callbacks update `push.token`. Availability
  stays complete, so each new boot reads the latest token. If the server
  needs immediate updates during an active session, forward changes from
  the app's registration service. A completed step won't run again by itself.

For a single request whose first success **or failure** should settle all
readers, use `Resumable<Data>` and deliver the result with `resume(returning:)`
or `resume(throwing:)`. Early input is buffered until the initial plan
succeeds. An initial plan failure takes precedence.

For `Resumable<Input>`, `operation.resume(with: result)` accepts a Swift
`Result` with either a specific error type or `any Error`. A
[typed resumable](plans.md#declare-a-failure-type) requires its declared
failure type in both `resume(with:)` and `resume(throwing:)`. You can pass
[`operation.resume(with:)` directly to a service](scope.md#replace-a-pending-payment).
The first delivery wins across all `resume` methods. A failure settles the
request once initial work succeeds. Keep recoverable APNs failures outside
the availability event.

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
    do throws(ExecutionError<any Error>) {
      let confirmation = try await link.value
      pending.complete(request, confirmation)
    } catch {
      switch error {
      case .cancelled(.reader): return
      case .cancelled: pending.invalidate(request)
      case .failed(let underlying): pending.fail(request, underlying)
      case .dependencyCycle: pending.fail(request, error)
      }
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

  var unlocked: Step<any Error> {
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
| `.idle` | The initial plan is waiting for its first reader or a scoped start. |
| `.running` | The operation is waiting for previous teardown or executing its initial plan. |
| `.awaitingResume` | The operation needs input. Instances without an initial plan start here. |
| `.resuming` | The continuation is being built or executed. |
| `.completed` | All work succeeded. Future readers receive the input. |
| `.failed(let failure)` | The diagnostic snapshot retains the underlying error. Reads replay `.failed(underlying)` or `.dependencyCycle`. |
| `.cancelled(let reason)` | Readers receive the same [`.cancelled(reason)`](scope.md#identify-cancellation). Teardown may still be in progress. |

Reading `state` in SwiftUI observes the lifecycle without initiating work.
`operation.state.isTerminal` is true for `.completed`,
`.failed` and `.cancelled`. Await cancellation to know when cleanup has finished.

Cancelling a reader throws `.cancelled(.reader)` and removes only its own
wait, even when it is the last one. Cancelling the shared operation delivers
`.cancelled(.explicit)` to its readers. For previous betas, see the
[migration notes](migration.md#update-cancellation-handling).
Use `await operation.cancel()` to end the shared operation, unblock readers
and join any executing plan. Teardown is cooperative. Cancelling an operation
from one of its own steps only requests cancellation to avoid waiting on itself.
A direct self-wait throws `.dependencyCycle`. The
[same guard](bootstrap.md#start-independent-work-outside-a-step) applies to
tasks launched inside a step, condition or continuation builder. It expires
when that closure returns.

Keep indirect dependencies acyclic. For example, if boot waits for
`linking.value` and the continuation waits for `bootstrap.readiness`, neither
can finish. Finish initialization independently and let the continuation
wait for it, as in the [bank example](#run-a-continuation-after-confirmation).

Terminal outcomes are permanent. To retry a completed operation, create a new instance.
