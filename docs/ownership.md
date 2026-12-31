# Own and replace executions

Each `spawn` returns an `Execution<Definition>`. Definitions can be values or classes.
Two ordinary `spawn` calls start two executions even with the same definition instance.

## Choose an identity

| Definition | What a second spawn does | Lookup |
| --- | --- | --- |
| Ordinary resident or ephemeral | Starts independently | Keep its handle |
| `Swappable` | Replaces the previous child of that type | `app[Session.self]` |
| `Swappable` with an explicit ID | Replaces only a matching ID | `app[Workspace.self, id: workspaceID]` |

Matching is local to one parent. Use an immutable business ID. Mutating an ID
during execution is unsupported. A lookup sees the replacement immediately,
while its work waits for predecessor cleanup. Rapid replacements preserve that chain.
The [display name](diagnostics.md#name-an-execution) never participates in matching.

The table describes ordinary `spawn`. [Restoration](scenarios.md#link-an-account)
with `from: .awaiting` reuses a matching swappable child until it leaves the tree.
The original definition and instrumentation stay in effect. Use plain `spawn`
to start a new attempt.

## Stop and clean up

`await execution.stop()` closes registration, cancels work, joins descendants,
then calls `func onStop(_ outcome: Outcome) async`. Cleanup is nonthrowing and
runs once per admitted execution. Handle cleanup errors in the application.
A stop from inside the subtree requests cancellation and returns to avoid a self-join.
A closed parent rejects new work with a terminal cancelled handle.

A cancelled task can still spawn children. Call `Task.checkCancellation()` first if
stale work must be suppressed. Cancelling a task reading `value` or `ready()` only
cancels that wait. Use `stop()` to interrupt the owner. Keep operations cooperative.
A step that ignores cancellation holds up teardown and replacements.

Both [requests](events.md#request-an-answer) and [operations](events.md#perform-work-locally)
belong to one caller and its execution. An already cancelled caller cannot start
either. Cancelling a pending call withdraws that call and joins its cleanup.
A [reply’s cleanup](events.md#answer-and-clean-up) can interrupt setup. The
cycle’s own cleanup waits for all of its work to return.

Keep the external root handle out of long-lived closures owned by the tree.
Use the supplied execution parameter or a weak capture. Public registration, lookup,
routing and observation use the main actor. Operations and cleanup keep their declared isolation.

## Prevent a late SDK start

Suppose an app creates an execution to wait for a callback and starts the SDK
separately. Its session should ignore `start()` after `cancel()`. Which of
these signals can the session use?

| Question | What to check |
| --- | --- |
| Has this split execution taken an answer? | [`execution.hasAcceptedAnswer`](scenarios.md#observe-answer-acceptance) (unreleased). |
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
