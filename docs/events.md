# Route events and complete callbacks

A `Hajime.Cycle` can own work without handling events. Register only the
types each feature understands. Its dependencies can use `Hajime.Cycle`
without importing the app’s event definitions.

## Register typed handlers

Use any `Sendable` value, including a URL, a feature enum or an app-wide enum.
Here the navigation owner handles links and passes scene changes to its parent.

```swift
enum SceneEvent: Sendable { case foreground, background }

let navigation = app.spawn(.resident("navigation")) { _ in
  prepareRouter
} events: {
  .on(URL.self) { url in
    .handled { navigate(to: url) }
  }
  .on(SceneEvent.self) { event in
    switch event {
    case .foreground: return .pass { refresh }
    case .background: return .pass
    }
  }
}

app.send(SceneEvent.foreground)
app.send(url)
```

A method reference supplies its own event type. A root or resident handler
returns `Hajime.Response<Never>`. A pending child that produces a receipt
uses `Hajime.Reply<Receipt>`. Both run synchronously on the main actor.

```swift
let analytics = app.spawn(.resident("analytics"), events: {
  .on(provider.sceneChanged)
  .on(provider.track)
})
```

Hajime installs the chain once before the child's startup runs. When a
[step creates a child](bootstrap.md#spawn-a-child-inside-a-step), its handlers
are available as soon as `spawn` returns. Earlier sends cannot reach a
future child. A second registration
for the same type on one cycle violates a precondition. Give separate
observers their own children. Registration order does not set priority.
Reusing a child keeps its original handlers.

Matching uses the exact runtime type. Type aliases share a registration.
A subclass and its base class are distinct types. For unrelated events with
the same payload, use distinct wrappers such as `PaymentID` and `AccountID`.
A send with no matching handler has no effect.

## Follow one delivery

Call `app.send(event)` at the app boundary. Delivery can pause for startup or
an asynchronous plan, so `send` returns `Void`. For a fallback, register the
same event type on the root. Its handler runs if the children pass or
disappear before handling the event. A send to a child stays inside that
child’s subtree, so it cannot reach a fallback on the root.

Handlers run synchronously on the main actor. Keep them fast. Return a plan
when delivery depends on its completion. To replace pending work as events
arrive, [submit a plan](ownership.md#submit-a-plan) with `policy: .replace`
and return `.handled`. Boot Lab uses this for links that arrive while locked.

| Response | What happens next |
| --- | --- |
| `.pass` | Visit the next recipient immediately. |
| `.pass { refresh }` | Run the plan, then continue even on failure. |
| `.handled` | Stop delivery. |
| `.handled { navigate }` | Stop delivery and run the plan. |
| `.finish { … }` | An ephemeral claims this callback and completes after startup. |

A send snapshots only matching handlers in the receiving subtree. A cycle
without a matching registration never queues the event, even during startup.
Its children still participate. The newest sibling’s subtree goes first, children
before parents. A stopped child drops out and a newly spawned child waits for
the next event. If an unready resident would block delivery, remaining ephemeral
handlers get first refusal in their existing order. If none consumes it,
the event waits at that resident. No handler sees the same delivery twice.

A resident drains one queue in arrival order across all matching types. A reentrant
send joins the tail during draining. Plans from different deliveries can
overlap. A second callback can therefore release the first event's suspended
plan. `send` returns without joining that plan.

### When a resident disappears

If a resident stops, fails startup or is replaced, events still waiting in
its queue continue in order to the next surviving handlers from the original
send. A later recipient can queue the event again until ready. Hajime skips
everyone already visited and every newly created child, including the
replacement. Stopping the root leaves no recipients.

For example, a session can be initializing when a deep link arrives. If the
session is replaced, the app’s URL handler can receive that link during
replacement. Check access there before navigating. If the link is valid
across sessions, the app can [wait for the current session](bootstrap.md#wait-for-a-resident)
in its response plan.

Once a handler returns `.handled` or `.finish`, the event stays consumed,
even if the work later fails or is cancelled. A `.pass { … }` plan continues
delivery after success or failure while its owner is alive. Stopping the
owner while the plan runs cancels the plan and ends that delivery.

The inbox has no fixed capacity. Hajime warns at 64 queued events and at
doubling thresholds. Coalesce high-frequency inputs in the app. Warnings
contain counts or error types and exclude event contents. Event plan failures
leave the cycle alive. Handle recoverable errors in the step.

## Complete a payment once

```swift
let payment = session.spawn(.ephemeral("payment"), policy: .replace) { _ in
  session.ready
  openProvider
} events: {
  .on(PaymentEvent.self) { event in
    if case .confirmed(let id, let code) = event, id == request.id {
      return .finish { try await provider.capture(code) }
    }
    return .pass
  }
  .on(SceneEvent.self) { event in
    guard case .foreground = event else { return .pass }
    return .pass { checkStatus }
  }
}

let receipt = try await payment.value
```

All handlers share one result. The first `.finish` reserves it immediately,
even if a different event type offers another answer during startup.
Startup failure wins over buffered input. While finishing, the handler can
classify another matching event. A second `.finish` is consumed without running
its closure. Other events continue. After removal, reject stale or duplicate
callback URLs in the app before treating a URL as an ordinary route.

Swift can infer the output when the first handler leads with `.finish`.
If the first handler only passes events or a guard returns `.pass` first,
supply the type in `.ephemeral("payment", Receipt.self)`.
A throwing completion propagates the original error to all readers. Use a
fresh child for retry. See [ownership](ownership.md#choose-a-policy).

## Finish a specific request

Use a handle when the callback already knows which request it belongs to.
Two requests can share a name and output type. Each SDK callback captures
its own child, so a late callback cannot finish a replacement.

```swift
let consent = session.spawn(.ephemeral("consent", URL.self))
sdk.requestConsent { result in
  consent.finish(with: result)
}
let url = try await consent.value
```

When the request belongs to startup, use the [startup parameter](bootstrap.md#use-the-starting-cycle)
to register the callback inside the child’s first step. This also keeps an SDK
presentation from running a second time when a caller reuses the child.

```swift
let consent = session.spawn(.ephemeral("consent", URL.self), policy: .reuse) { consent in
  Step("request-consent") { @MainActor in
    sdk.requestConsent { result in consent.finish(with: result) }
  }
}
let url = try await consent.value
```

The step returns after requesting consent. A synchronous callback is safe.
Await `consent.value` outside the child. Waiting for it in its own startup
would be a self-dependency.

Omit `events` when the callback is the only source of an answer. A child
without handlers or an explicit result type defaults to `Void`. Startup
alone never completes it. An answer can arrive before startup ends.

| Call | Use it when |
| --- | --- |
| `unlock.finish()` | Success has no payload. |
| `consent.finish(with: result)` | The SDK supplies a Swift `Result`. Inline `.success(url)` and `.failure(error)` also work. |
| `payment.finish { try await provider.capture(code) }` | The answer needs more work. The child owns that operation and joins it during teardown. |

All three calls return immediately on any executor. A `true` return reserves
the answer. A duplicate, stopped or replaced handle returns `false` and never
runs the supplied operation. A browser return and an SDK callback can target
the same child. The first direct call or routed `.finish` wins.

The synchronous event handler selects the response on the main actor.
Both forms of `finish` preserve the async operation’s declared isolation.
Use `.finish { @MainActor in … }` for main-actor work and capture only
sendable values when passing data between actors.

`isPending` is an observable snapshot. It becomes false as soon as an answer
is reserved or the child ends. Use the return value of `finish` when callers
can race. During `.finishing`, `isPending` and `state.isTerminal` are both
false. Startup must still succeed, and stop or replacement can interrupt
completion. Await `value` for the outcome after cleanup.

## Restore a cold return

Persist and validate pending request IDs in the app. Before sending a valid
return, reconstruct the pending child without the provider-opening step.
Use the same completion and explicitly await `app.ready()` inside it if needed.
If restoration finishes after delivery began, the original snapshot cannot
include the new child. Have the app claim that return explicitly. Invalidate
cancelled or completed IDs so they cannot reopen a transaction. Never block a
required startup step on a completion that itself awaits that startup.

## Reuse a plan across locks

Create an ephemeral per lock. The [sample](../SampleApp/README.md) calls
`gate.finish()` on the current child. For a reusable navigation plan, look up
the current gate in a step and recheck access before navigating.

```swift
Step("unlock") { @MainActor in
  while let gate = access.currentGate { try await gate.value }
}
```

A saved `gate.wait` step always refers to the same void child, even if
the app later replaces the gate. Access policy and UI presentation belong to the app.

## Keep push availability across sessions

The [push registration example](scenarios.md#register-for-push-notifications)
keeps the first-token wait under a resident push provider. Replacing a session
cancels only that session's `available.wait` step. The app stores the latest token before calling
`available.finish()` and handles rotations separately. A transient failure leaves the
first-token wait pending until the app retries successfully or stops the owner.
