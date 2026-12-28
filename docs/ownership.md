# Own work and child cycles

Use `try await plan.run()` when the caller owns the entire operation. Use a
cycle when a session or feature should keep work alive across callers.
Create and interact with cycles on the main actor. Plan steps retain the
isolation of their operations.

## Run a plan

```swift
let refresh = Plan("refresh") {
  download
  persist
}
try await session.run(refresh, policy: .reuse)
try await session.run("refresh", policy: .replace) {
  download
  persist
}
```

Calls suspend until the selected plan returns. Cancelling a caller ends
only its own wait. When an event handler should run a plan before continuing
delivery, return [`.pass { … }`](events.md) instead.

## Choose a policy

The same policies apply to `run` and `spawn`. Matching is local to one parent.

| Policy | Behaviour |
| --- | --- |
| `.independent` (default) | Run separately and stay outside matching. |
| `.reuse` | Share the existing pending work or start fresh. |
| `.replace` | Revoke the previous match and wait for cleanup before starting new work. |

A plan matches its explicit name or copies of the same unnamed plan.
A resident matches its name. An ephemeral matches its name and output type.
These three namespaces are independent. Keep labels stable and free of
personal data. Correlate callbacks in the app. A name identifies work
for matching and telemetry, never a user's transaction.

```swift
let session = app.spawn(.resident("session"), policy: .replace) {
  app.ready
  loadAccount
}

let prompt = session.spawn(.ephemeral("authorize"), policy: .reuse) {
  presentPrompt
} onEvent: { event in
  if case .authorized(let account) = event {
    return .finish { account }
  }
  return .pass
}
let account = try await prompt.value
```

Before a replacing `spawn` returns, Hajime requests cancellation of the
previous child's work. The replacement can accept a callback while its
predecessor is returning. Its startup waits for cleanup and completion runs
only after successful startup. Use the returned handle. A later call after
completion creates a new attempt.

## End an owner

`await session.stop()` detaches handlers, discards queued events and requests
cancellation throughout the subtree. It joins startup, released background
groups, event plans, ordinary plans and children. A member requesting its own
shutdown returns after requesting cancellation. Join from outside before
disposing shared resources. A child ending leaves siblings and parents alive.

Keep the root strongly referenced. Releasing it requests cancellation even if
a child is retained. Avoid capturing the owner strongly in a stored handler.
For long-lived services prefer a weak capture or inject a separate dependency.
See [cancellation reasons](errors.md#identify-cancellation).
