# Handle failures

`ready()`, `value` and `request` throw the original application error. Inspect
`Failure.error` in observable state, progress or cleanup. Timing hooks receive
only its type. Never put sensitive information in step names.

Use `CancellationReason.isCancellation(error)` for Swift cancellation and Hajime
cancellation. Use `catch let cause as CancellationReason` to distinguish
`.reader`, `.explicit`, `.replaced` and `.parentStopped`. A cancelled reader leaves
other readers and the execution alone. A cancelled request withdraws its interaction.

A readiness `Timeout` ends that wait. A request timeout ends the pending interaction
and joins its cleanup. `RequestError.unhandled` means no handler was registered.
`RequestError.abandoned` means the handler released its last unanswered responder.

A direct self-wait throws `DependencyCycle`. A child cannot complete its own
startup by asking an ancestor to wait for that same child. Hajime can detect
direct dependencies through request handlers, but application-level cycles involving
multiple services or queued events must be prevented by the application.

For retry, spawn a fresh definition. See [replacement](ownership.md).
