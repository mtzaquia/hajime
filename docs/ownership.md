# Own work and child cycles

Use `try await plan.run()` when the caller owns the entire operation. Use a
cycle when a session or feature should keep work alive across callers.
Create cycles and route events on the main actor. You can read `isPending`
and [finish a specific request](events.md#finish-a-specific-request) on any
executor. Steps, conditions, direct and routed completion closures and
`onStop` retain their declared isolation.

A [startup parameter](bootstrap.md#use-the-starting-cycle) lets a step
create children under the cycle being initialized. Calling
[`session.spawn(…)`](bootstrap.md#spawn-a-child-inside-a-step) creates or reuses
a child of `session`, even if another cycle runs the plan. Cancelling the
wait leaves ownership unchanged.

## Submit a plan

Call `submit` on the main actor to give a cycle work from a synchronous
callback. For example, each search can replace the previous one without
starting a separate `Task` to schedule it.

```swift
session.submit("search", policy: .replace) {
  search
  showResults
}
```

Hajime selects the execution before returning. A replacement requests
cancellation immediately and waits for cleanup before running its steps.
Submissions on a replacement cycle also wait for the previous cycle's
cleanup. Independent plans can overlap. Include `session.ready` as the first step
if the work needs the session to finish startup.

Keep the result to wait for a submitted plan. Multiple callers can share
one refresh by passing the same plan with `.reuse`.

```swift
let refresh = Plan("refresh") {
  download
  persist
}
let update = session.submit(refresh, policy: .reuse)
try await update.value
```

Both submitted plans and ephemeral children conform to `Hajime.Pending`.
Pass `some Hajime.Pending<Void>` to a helper that only needs the name and
outcome. A submitted plan finishes when its work returns. Only an
ephemeral such as `Hajime.Ephemeral<Void>` accepts an external answer
through `finish` and exposes `isPending`.

Use `.wait` to include either void result in another plan. Here the screen
needs both the refresh and an unlock callback.

```swift
let screen = Plan("screen") {
  Parallel {
    update.wait
    gate.wait
  }
  showScreen
}
try await screen.run()
```

Each run waits for the same two outcomes. To submit fresh work on each
run, call `submit` inside a step. The inline builder executes at submission
time, even on reuse, so keep side effects inside steps.

Discarding the result or cancelling a reader leaves the execution running.
A task already cancelled at submission gets `.reader` without replacing
anything. A stopped owner rejects submissions with `.scopeEnded`.
Hajime [logs each failed execution once](diagnostics.md), even if no one
reads its result. Use [`.pass { … }`](events.md) when event delivery
must wait for a plan before continuing.

## Choose a policy

A parent owns at most one active resident per name. Spawning it again
returns the same handle, even during startup. **Use `.replace` to switch
accounts** or change its startup or handlers. For a dependency that can
follow replacements, [wait on the parent](bootstrap.md#wait-for-a-resident).

| Policy | Resident | Ephemeral or plan |
| --- | --- | --- |
| `.reuse` | Default. Return the active child or create one. | Share pending work or start fresh. |
| `.replace` | Revoke the previous child and join its cleanup before startup. | Replace matching work after requesting cancellation and joining cleanup. |
| `.independent` | Unavailable. | Default. Run separately and stay outside matching. |

A plan matches its explicit name or copies of the same unnamed plan.
A resident matches its name. An ephemeral matches its name and output type.
These three namespaces are independent. Registered event types do not
affect matching. Reuse keeps the original startup, event handlers and
`onStop` closure. Keep labels stable and free of
personal data. Capture the original handle in an SDK callback. Match incoming
URLs to requests in the app. A name identifies work
for matching and telemetry, never a user's transaction.

```swift
let session = app.spawn(.resident("session"), policy: .replace) { _ in
  app.ready
  loadAccount
}

let prompt = session.spawn(.ephemeral("authorize"), policy: .reuse) { _ in
  presentPrompt
} events: {
  .on(AuthorizationEvent.self) { event in
    if case .authorized(let account) = event {
      return .finish { account }
    }
    return .pass
  }
}
let account = try await prompt.value
```

Before a replacing `spawn` returns, Hajime requests cancellation of the
previous child's work. The replacement can accept a callback while its
predecessor is returning. Its startup waits for cleanup and completion runs
only after successful startup. Use the returned handle. A later call after
completion creates a new attempt.

## End an owner

`await session.stop()` detaches handlers and requests cancellation throughout
the subtree. [Events waiting for readiness](events.md#when-a-resident-disappears)
can continue to surviving recipients outside it. The stop joins startup, released background
groups, event plans, ordinary plans and children. A member requesting its own
shutdown returns after requesting cancellation. Join from outside before
disposing shared resources. A child ending leaves siblings and parents alive.

Keep the root strongly referenced. Releasing it requests cancellation even if
a child is retained. Avoid capturing the owner strongly in a stored handler.
For long-lived services prefer a weak capture or inject a separate dependency.
See [cancellation reasons](errors.md#identify-cancellation).

## Clean up on stop

Use `onStop` on a root, resident or ephemeral when a resource outlives the
step that acquired it. For example, a sign-in sheet can stay open while the
app waits for a callback. The [SSO example](scenarios.md#sign-in-with-sso)
dismisses it when the request ends.

`onStop` is a nonthrowing, sendable async closure. It runs
once per accepted lifetime, even if startup fails or the cycle ends before
its first step. Make cleanup safe for partial setup. Use `_ in` to ignore
the outcome or match the terminal `Hajime.State` when it matters.
Specify `@MainActor` for cleanup that touches UI or main-actor state.

```swift
let session = app.spawn(.resident("session"), policy: .replace) { _ in
  loadAccount
} onStop: { @MainActor outcome in
  if outcome == .cancelled(.replaced) {
    await drafts.save()
  }
  sdk.clearIdentity()
}
```

Each cycle waits for its own work and children to return before calling
`onStop`. Sibling cleanup can overlap. A replacement and its descendants
wait for the previous lifetime’s cleanup before running startup steps or
submitted plans. Handlers can still accept callbacks during that wait.
Keep cleanup independent of the replacement’s readiness. Await cleanup
directly inside the closure. A task launched and left running there can
outlive the cycle.

An ephemeral passes `.finished` on success, `.failed(failure)` on failure
or `.cancelled(reason)` on cancellation. Its result becomes available after
the closure returns. Cancelling a reader alone leaves the operation alive.
Handle any cleanup errors in the closure. They never change the outcome
or appear in `nonFatalFailures`.

The closure runs after ongoing work returns. If a running SDK operation
needs a cancellation request to return, arrange that inside the operation
with Swift’s `withTaskCancellationHandler`. Waiting for `onStop` there
would deadlock.
