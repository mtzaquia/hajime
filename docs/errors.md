# Handle failures

`ready()`, `value` and `request` throw the original application error. Inspect
`Failure.error` in observable state, progress or cleanup. Timing hooks receive
only its type. Never put sensitive information in step names.

Use `CancellationReason.isCancellation(error)` for Swift cancellation and Hajime
cancellation. Use `catch let cause as CancellationReason` to distinguish
`.reader`, `.explicit`, `.replaced` and `.parentStopped`. A cancelled reader leaves
other readers and the execution alone. Cancelling a task awaiting `request` withdraws the interaction.

`try await app[ready: Session.self]` waits across failed and stopped children. It
throws `.reader` when the caller cancels and `.parentStopped` when `app` closes.
Use `session.ready()` to handle a specific startup error. A grouped
`Hajime.ready` wait ends if any selected parent closes. Its timeout covers
every dependency and replacement.

A readiness `Timeout` ends that wait. A timeout on `request` cancels the pending work
and joins its cleanup. `RequestError.unhandled` means no handler was registered.
`RequestError.abandoned` means the handler released its last unanswered reply.

A direct self-wait throws `DependencyCycle`. A child cannot complete startup
by asking an ancestor to wait for that same child. A cleanup handler cannot
await its own replacement's readiness, result or request handler either.
The replacement needs that cleanup to finish before it can run.

Keep waits between services acyclic. In particular, avoid making startup
depend on an ordinary event held in that execution's readiness queue.

## Request cancellation

For a pending request, **the first withdrawal Hajime accepts wins**. The caller
receives the same cancellation reason as the registered handler’s `pending.onStop` hook.

| What ends the pending interaction | Reason |
| --- | --- |
| The caller cancels its task | `.reader` |
| The requesting execution is stopped directly | `.explicit` |
| An ancestor stops the requesting execution | `.parentStopped` |
| The requesting execution is replaced | `.replaced` |

Calling `Task.cancel()` elsewhere doesn't establish precedence. If the request
accepts replacement before it sees caller cancellation, both cleanup and the
caller see `.replaced`. If it accepts caller cancellation first, both see
`.reader` even if sign-out happens during dismissal. An SDK callback after
either withdrawal gets `false` from `finish(with:)`.

For a new request, call `request` again. To retry a failed execution,
[spawn a fresh definition](ownership.md).
