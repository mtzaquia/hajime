# Route events and delegate requests

## Send an event

Forward a platform value once with `app.send(url)`. Each definition registers
at most one handler per concrete Sendable type in `var events: Events`.
Each handler makes a synchronous decision on the main actor.

| Decision | Result |
| --- | --- |
| `.handled` | Consume immediately |
| `.pass` | Continue immediately |
| `.handled { owner in … }` | Consume, then run owned work |
| `.pass { owner in … }` | Run owned work before continuing |

The trailing closure is ordinary async throwing Swift. An error is logged by type.
A failed pass continues if its owner survives. Stopping that work ends the route.
Independent event jobs can overlap. `send` returns `Void`. A queued event or
an asynchronous pass can reach its next handler after `send` returns. Put
fallback navigation in the root handler so it only runs if the event reaches
the root. Use a [request](#request-an-answer) when the caller needs a reply.

## Handle a cold return

Existing ephemeral interceptors get first chance in newest-subtree order.
An initializing entry point queues ordinary delivery until ready, then snapshots
the registered subtree. It skips interceptors already visited. Start the relevant
residents before the entry point becomes ready. Grandchildren created after that
snapshot are outside this route.

Matching initializing residents queue in order. If one disappears before claiming
the event, delivery continues along the original route. A replacement never inherits
its predecessor's queue. A root shutdown ends pending delivery. Handle stale provider
URLs explicitly so they cannot fall through to general navigation.

## Request an answer

```swift
struct PresentLock: Request {}

struct Window: Resident {
    let present: @MainActor @Sendable (@escaping @MainActor () -> Void) -> Void

    var requests: Requests {
        .handle(PresentLock.self) { @MainActor pending in
            present { pending.finish() }
        }
    }
}
```

Use `try await owner.request(PresentLock())` inside a step. For a typed answer,
declare `typealias Answer` on the request and use `finish(with: result)`.
Lookup starts at the requesting execution and walks up to the first matching handler.
The optional first handler argument is the provider's execution. The caller owns the
interaction. Registering a duplicate handler on the same definition is a programmer error.

Responders can finish on any executor. A synchronous answer is reserved until the handler
returns successfully. A thrown initiation error wins. A callback must retain its responder.
A second or late finish returns false. Register one `pending.onStop { outcome in … }`
during initiation to dismiss UI or interrupt an SDK operation. It runs on every outcome.
Cancellation can begin cleanup while initiation is still running. The caller waits for
both to finish. A request timeout includes time queued behind predecessor cleanup.
If the caller cancels or times out in that queue, the handler never starts.
Once initiation starts, the caller still joins cleanup even after the timeout. See [failures](errors.md).
