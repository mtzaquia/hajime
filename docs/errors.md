# Handle execution errors

`plan.run()`, `session.run(…)`, `operation.value` and `boot.waitUntilReady()`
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
  _ boot: Bootstrap,
  handle: (any Error) -> Void
) async {
  do {
    try await boot.waitUntilReady()
  } catch is Hajime.DependencyCycle {
    assertionFailure("Initialization waited for itself")
  } catch {
    guard !Hajime.isCancellation(error) else { return }
    handle(error)
  }
}
```

A failure snapshot from `boot.state`, `boot.progress` or `operation.state`
stores the same error in `failure.error`. Use `failure.errorType` for
diagnostics and keep private error descriptions out of logs.

## Identify cancellation

Catch `CancellationReason` when the cause affects what you do next. For
example, leaving an authorization screen can cancel one reader while the
request remains available for another screen.

```swift
import Hajime

func readPayment(_ payment: Resumable<Int>) async throws {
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
| `.replaced` | A newer matching scope member replaced the operation. |
| `.scopeEnded` | The scope closed or rejected work submitted after closure. |

`Hajime.isCancellation(error)` recognizes both Swift's `CancellationError` and
all four Hajime reasons. A `catch is CancellationError` alone misses Hajime
cancellation. A step or callback forwarding Swift cancellation or a different
reader's `.reader` ends the receiving operation with `.explicit`. Forwarding
`.replaced` or `.scopeEnded` preserves the reason for current and later readers.

## Wait for cleanup

A cancelled caller running `plan.run()` waits for its work to return.
For shared work, readers can receive cancellation while cleanup is still
running. Await the owner's `cancel()` from outside the operation before
disposing of resources. [Bootstrap replacement](bootstrap.md#start-wait-and-stop)
moves pending readiness waiters to the next attempt.

A direct self-wait, including a scoped plan reusing itself, throws
`Hajime.DependencyCycle`. Keep indirect dependencies acyclic. For example,
deliver [a callback](resumable.md#run-a-continuation-after-confirmation)
before waiting for readiness if initialization needs that callback.
