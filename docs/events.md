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
For a split operation, [observe answer acceptance](scenarios.md#observe-answer-acceptance)
on the execution itself.

## Handle a cold return

Hajime first offers the event to live `Awaiting` matchers of its exact runtime
type, including during preparation. It visits newest subtrees first, descendants
before parents. A matcher returns `.pass` or `.handled(answer)`. A match consumes
the event before ordinary handlers run. Reentrant sends join the entry point's queue.

An initializing entry point holds unclaimed events for ordinary delivery.
Register [restored children](scenarios.md#link-an-account) before that entry
point becomes ready. A new matcher sees the older queued events of its type
when the next event of that type arrives or when the entry point becomes ready,
whichever comes first. Each matcher sees an event at most once.

For example, the root receives a payment confirmation, the session restores
the payment, then a cancellation URL arrives. The payment sees the confirmation
first, even if the root is still starting. Both URLs must go through the same
entry point for this ordering. A targeted `payment.send(url)` bypasses the root's
queue. Check access in the continuation before acting on an accepted answer.

Ordinary delivery uses a snapshot, with ephemeral handlers before resident handlers.
Children added later are outside that route. Send order governs synchronous
routing. Asynchronous work can finish in a different order.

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
