# Route events and complete callbacks

Choose a single sendable event type for a tree. A link-only app can use
`URL`. With multiple features, give each its own payload and add one case
to the central enum. Use a default `.pass` for events a feature does not own.

```swift
enum AppEvent: Sendable {
  case foreground
  case openURL(URL)
  case paymentConfirmed(id: Int, code: String)
  case unlocked
  case tokenAvailable
}
```

## Follow one delivery

Call `app.send(event)` at the app boundary. Handlers run synchronously on the
main actor. Keep them fast. Put side effects in the returned plan or completion.

| Response | What happens next |
| --- | --- |
| `.pass` | Visit the next recipient immediately. |
| `.pass { refresh }` | Run the plan, then continue even on failure. |
| `.handled` | Stop delivery. |
| `.handled { navigate }` | Stop delivery and run the plan. |
| `.finish { … }` | An ephemeral claims this callback and completes after startup. |

A send snapshots the subtree. The newest sibling's subtree goes first, children
before parents. A stopped child drops out and a newly spawned child waits for
the next event. If an unready resident would block delivery, remaining ephemeral
handlers get first refusal in their existing order. If none consumes it,
the event waits at that resident. No handler sees the same delivery twice.

Each resident invokes queued handlers in order of arrival there. A reentrant
send joins the tail during draining. Plans from different deliveries can
overlap. A second callback can therefore release the first event's suspended
plan. `send` returns without joining that plan. Startup failure or stopping a
resident discards its queued routes. Stopping a cycle cancels its running
event work and suppresses outstanding propagation from that owner.

The inbox has no fixed capacity. Hajime warns at 64 queued events and at
doubling thresholds. Coalesce high-frequency inputs in the app. Warnings
contain counts or error types and exclude event contents. Event plan failures
leave the cycle alive. Handle recoverable errors in the step.

## Complete a payment once

```swift
let payment = session.spawn(.ephemeral("payment"), policy: .replace) {
  session.ready
  openProvider
} onEvent: { event in
  switch event {
  case .paymentConfirmed(let id, let code) where id == request.id:
    return .finish { try await provider.capture(code) }
  case .foreground:
    return .pass { checkStatus }
  default:
    return .pass
  }
}

let receipt = try await payment.value
```

Registration precedes startup. An early match reserves completion immediately.
Startup failure wins over buffered input. While finishing, the handler can
classify another matching event. A second `.finish` is consumed without running
its closure. Other events continue. After removal, reject stale or duplicate
callback URLs in the app before treating a URL as an ordinary route.

Swift infers the output from a leading `.finish`. When a guard first returns
`.pass`, supply the type in `.ephemeral("payment", Receipt.self)`.
A throwing completion propagates the original error to all readers. Use a
fresh child for retry. See [ownership](ownership.md#choose-a-policy).

## Restore a cold return

Persist and validate pending request IDs in the app. Before sending a valid
return, reconstruct the pending child without the provider-opening step.
Use the same completion and explicitly await `app.ready()` inside it if needed.
If restoration finishes after delivery began, the original snapshot cannot
include the new child. Have the app claim that return explicitly. Invalidate
cancelled or completed IDs so they cannot reopen a transaction. Never block a
required startup step on a completion that itself awaits that startup.

## Reuse a plan across locks

Create an ephemeral per lock. The [sample](../SampleApp/README.md) sends
`.unlock` to complete it. For a reusable navigation plan, look up the current
gate in a step and recheck access before navigating.

```swift
Step("unlock") { @MainActor in
  while let gate = access.currentGate { try await gate.value }
}
```

A pending void child directly embedded in a plan always refers to that one
instance. Access policy and UI presentation belong to the app.

## Keep push availability across sessions

Spawn a single availability child under the root. Retain its handle for late
readers. The app stores the latest token before sending `.tokenAvailable`.
Transient registration failure leaves the child pending. Retry from the app.

```swift
let available = app.spawn(.ephemeral("push-available")) {
  registerForNotifications
} onEvent: { event in
  if case .tokenAvailable = event { return .finish {} }
  return .pass
}

let session = app.spawn(.resident("session"), policy: .replace) {
  Background {
    available
    associateLatestToken
  }
}
```

Replacing a session cancels only that session's wait. Later sessions can
read the same successful availability result. Store token rotations separately.
