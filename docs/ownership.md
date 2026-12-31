# Own and replace executions

Each `Hajime.start` creates an independent tree. Retain its root handle for
as long as that tree should live. To restart the whole tree in order, await
`app.stop()` before starting the next root.

## Choose a parent

Put work under the execution whose end should stop it. A child can outlive
the screen awaiting its result, but it cannot outlive its parent.

| Work | Owner | Why |
| --- | --- | --- |
| Push token availability | App | A sign-out should leave registration intact. |
| Profile and SDK identity | Session | Signing out must clear that user's identity. |
| Bank transfer | Session | Closing a screen can leave the transfer active. Signing out cancels it. |
| Navigation that must stop on relock | Access resident | Replacing access cancels pending navigation. |

For a local call with the same lifetime as its step, await it directly.
A [request handler](events.md#request-an-answer) can live higher in the tree
than the work that uses it.

## Replace a child

Each parent has at most one active direct child of each concrete type.
Spawning the same type again replaces the previous execution. This applies to
residents and ephemerals, including repeated use of the same class instance.

In the [quick start](../README.md#five-minute-start), `app.spawn(Session(user: "Ada"))`
replaces the session and its transfers. `session.spawn(Transfer(id: 42))`
replaces only the transfer under that session. Use `try await app[ready: Session.self]`
to [wait for a ready session](bootstrap.md#choose-the-right-wait).

Read `app[current: Session.self]` to observe the current session, even during
startup. When the child changes, SwiftUI can read the subscript again to
get the replacement. It returns `nil` as soon as the child begins stopping.
This also works for ephemerals, such as `session[current: Transfer.self]`.

**Keep the handle for a specific attempt.** An SDK callback can arrive after
another transfer has started. Capture the original handle from `spawn` or
validate the transaction ID before sending a callback to the current child.

The definition's properties, display name and any `Identifiable.id` have no
effect on replacement. Each execution gets its own `info.id` for diagnostics.
Two parents can each run a `Transfer`. Under one parent, model concurrent
transactions in a service or give separate features distinct cycle types.

The replacement’s matcher can accept an early callback immediately. Its steps
wait for the predecessor’s work and cleanup.
Rapid replacements preserve that order. A previous handle keeps its own
outcome. An active execution ends with `.replaced`, while an execution
already stopping keeps the outcome it has committed.

[Restore](scenarios.md#link-an-account) only a saved operation that needs a
new execution. To reach a live operation, send the event through the root.
Restoring again discards the old wait and starts with no accepted answer.

## Stop and clean up

`await execution.stop()` closes registration, cancels work, joins descendants,
then calls `func onStop(_ outcome: Outcome) async`. Cleanup is nonthrowing and
runs once per admitted execution. Handle cleanup errors in the application.
A stop from inside the subtree requests cancellation and returns to avoid a self-join.
The same applies when cleanup stops a replacement waiting for that cleanup.
A closed parent rejects new work with a terminal cancelled handle.

A cancelled task can still spawn children. Call `Task.checkCancellation()` first if
stale work must be suppressed. Cancelling a task awaiting `value`, `ready()` or a
child subscript cancels only that wait. Use `stop()` to interrupt the owner. Keep operations cooperative.
A step that ignores cancellation holds up teardown and replacements.

A [request](events.md#request-an-answer) belongs to its caller and the requesting
execution. Cancelling either withdraws that pending request. Request cleanup can
interrupt the handler during setup. The cycle's own cleanup waits for all its work
to return.

Keep the external root handle out of long-lived closures owned by the tree.
Use the supplied execution parameter or a weak capture. Public registration, lookup,
routing and observation use the main actor. Operations and cleanup keep their declared isolation.

## Prevent a late SDK start

Suppose an app creates an execution to wait for a callback and starts the SDK
separately. Its session should ignore `start()` after `cancel()`. Which of
these signals can the session use?

| Question | What to check |
| --- | --- |
| Has this split execution taken an answer? | [`execution.hasAcceptedAnswer`](scenarios.md#observe-answer-acceptance). |
| Did the operation succeed? | Await `execution.value` for the final result. |
| Has teardown begun? | `execution.outcome != nil`, including during `.stopping`. |
| Has cleanup finished? | `execution.isTerminal`. |

If the app defines a `.cancelled` answer, Hajime treats it like any other
accepted answer. To avoid opening an SDK after an answer or stop, check
`!execution.hasAcceptedAnswer && execution.outcome == nil` on the main actor
immediately before starting the SDK.

`Task { await execution.stop() }` only schedules a stop. A synchronous
`start()` can run before that task reaches `stop()` on the main actor.
If the app owns both calls, serialize them on the same actor. Have `cancel()`
mark the session cancelled **before** scheduling the stop, and have `start()`
check that state immediately before opening the SDK, with no suspension in between.
