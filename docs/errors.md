# Handle failures

`ready()`, `value`, `request` and `perform` throw the original application error. Inspect
`Failure.error` in observable state, progress or cleanup. Timing hooks receive
only its type. Never put sensitive information in step names.

Use `CancellationReason.isCancellation(error)` for Swift cancellation and Hajime
cancellation. Use `catch let cause as CancellationReason` to distinguish
`.reader`, `.explicit`, `.replaced` and `.parentStopped`. A cancelled reader leaves
other readers and the execution alone. Cancelling a task awaiting `request` or `perform` withdraws the interaction.

A readiness `Timeout` ends that wait. A timeout on `request` or `perform` cancels the pending work
and joins its cleanup. `RequestError.unhandled` means no handler was registered.
`RequestError.abandoned` means the handler released its last unanswered reply.

A direct self-wait throws `DependencyCycle`. A child cannot complete its own
startup by asking an ancestor to wait for that same child. Hajime can detect
direct dependencies through request handlers, but application-level cycles involving
multiple services or queued events must be prevented by the application.

## Request cancellation

For `request` and `perform`, **the first withdrawal Hajime accepts wins**. The caller
receives the same cancellation reason as a registered `reply.onStop` hook (unreleased).

| What ends the pending interaction | Reason |
| --- | --- |
| The caller cancels its task | `.reader` |
| The owner or reply is stopped directly | `.explicit` |
| An ancestor stops the requesting execution | `.parentStopped` |
| The owner or a matching keyed operation is replaced | `.replaced` |

Calling `Task.cancel()` elsewhere doesn't establish precedence. If the request
accepts replacement before it sees caller cancellation, both cleanup and the
caller see `.replaced`. If it accepts caller cancellation first, both see
`.reader` even if sign-out happens during dismissal. An SDK callback after
either withdrawal gets `false` from `finish(with:)`.

For a new request, call `request` again. To retry a failed execution,
[spawn a fresh definition](ownership.md).
