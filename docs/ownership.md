# Own and replace executions

Definitions can be values or classes. A `Execution<Definition>` holds one execution.
Calling `spawn` twice starts two executions even with the same definition instance.

## Choose an identity

| Definition | What a second spawn does | Lookup |
| --- | --- | --- |
| Ordinary resident or ephemeral | Starts independently | Keep its handle |
| `Swappable` | Replaces the previous child of that type | `app[Session.self]` |
| `Swappable` with an explicit ID | Replaces only a matching ID | `app[Workspace.self, id: workspaceID]` |

Matching is local to one parent. Use an immutable business ID. Mutating an ID
during execution is unsupported. A lookup sees the replacement immediately,
while its work waits for predecessor cleanup. Rapid replacements preserve that chain.

## Stop and clean up

`await execution.stop()` closes registration, cancels work, joins descendants,
then calls `func onStop(_ outcome: Outcome) async`. Cleanup is nonthrowing and
runs once per admitted execution. Handle cleanup errors in the application.
A stop from inside the subtree requests cancellation and returns to avoid a self-join.
A closed parent rejects new work with a terminal cancelled handle.

A cancelled task can still register work. Call `Task.checkCancellation()` first if
stale work must be suppressed. Cancelling a task reading `value` or `ready()` only
cancels that wait. Use `stop()` to interrupt the owner. Keep operations cooperative.
A step that ignores cancellation holds up teardown and replacements.

Keep the external root handle out of long-lived closures owned by the tree.
Use the supplied execution parameter or a weak capture. Public registration, lookup,
routing and observation use the main actor. Operations and cleanup keep their declared isolation.
