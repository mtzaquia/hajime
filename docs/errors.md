# Handle execution errors

`plan.run()`, `session.submit(…).value`, `operation.value` and `boot.ready()`
all use ordinary Swift `throws`. An application error reaches the caller
unchanged. Hajime reports cancellation as `CancellationReason` and a direct
self-wait as `Hajime.DependencyCycle`.

## Forward the original failure

Pass a caught application error directly to the handler that understands it.
The same handler can distinguish a required update from a network failure
on first launch and after sign-in or sign-out.

```swift
import Hajime

func awaitLaunch(
  _ boot: Hajime.Cycle,
  handle: (any Error) -> Void
) async {
  do {
    try await boot.ready()
  } catch is Hajime.DependencyCycle {
    assertionFailure("Initialization waited for itself")
  } catch {
    guard !Hajime.isCancellation(error) else { return }
    handle(error)
  }
}
```

A failure snapshot from `boot.state`, `boot.progress` or an ephemeral’s `state`
stores the same error in `failure.error`. Use `failure.errorType` for
diagnostics and keep private error descriptions out of logs.

For a [shared resident](bootstrap.md#wait-for-a-resident), the parent reports
the original startup error even if the child has already finished cleanup.
Handle it directly at `try await app.ready(.resident("session"))`. To retry,
spawn the shared resident again with its startup work. Repeating the wait
alone keeps returning the same failure.

## Handle a readiness timeout

`try await session.ready(timeout: .seconds(5))` and
`try await app.ready(.resident("session"), timeout: .seconds(5))` can
throw `Hajime.Timeout`. Catch it separately from cancellation. The wait
ends while the cycle keeps running. If an uncaught timeout escapes a
required step, the enclosing startup fails like any other step failure.

## Identify cancellation

Catch `CancellationReason` when the cause affects what you do next. For
example, leaving an authorization screen can cancel one reader while the
request remains available for another screen.

```swift
import Hajime

func readPayment(_ payment: Hajime.Ephemeral<Int>) async throws {
  do {
    print(try await payment.value)
  } catch CancellationReason.reader {
    return
  }
}
```

Here all other errors propagate to the caller. Use the delivered reason
even if a second cancellation follows.

| Reason | What ended |
| --- | --- |
| `.reader` | The calling task was cancelled. A shared operation can continue for other readers. |
| `.explicit` | Someone cancelled the operation, or its work or callback reported cancellation. |
| `.replaced` | A newer matching plan or child replaced the operation. |
| `.scopeEnded` | The parent stopped or rejected work submitted after closure. |

`Hajime.isCancellation(error)` recognizes both Swift's `CancellationError` and
all four Hajime reasons. A `catch is CancellationError` alone misses Hajime
cancellation. A step or callback forwarding Swift cancellation or a different
reader's `.reader` ends the receiving operation with `.explicit`. Forwarding
`.replaced` or `.scopeEnded` preserves the reason for current and later readers.

## Wait for cleanup

A cancelled caller running `plan.run()` waits for its work to return.
With `try await session.submit(plan).value`, the session accepts the work
even if the caller is already cancelled. The wait then throws `.reader`.
Check cancellation before submitting if the work should be skipped.
For shared work, readers can receive cancellation while cleanup is still
running. Await the owner's `stop()` from outside the operation before
disposing of resources. A replacement starts a fresh lifetime.
Existing waiters keep the original outcome.

The [`onStop` closure](ownership.md#clean-up-on-stop) cannot throw. If
cleanup can fail, catch the error there and decide whether to report it,
retry or continue releasing other resources.

A direct self-wait, including a submitted plan reusing itself, throws
`Hajime.DependencyCycle`. Keep indirect dependencies acyclic. For example,
deliver [a callback](events.md)
before waiting for readiness if initialization needs that callback.
