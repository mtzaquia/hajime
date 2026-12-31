# Route events and request capabilities

## Decide where a callback belongs

Consider a bank authorization. The SDK can deliver the very same URL in
three different ways. Follow the path by which it arrives.

| Who receives the URL? | What happens next? |
| --- | --- |
| The feature's own completion closure | Handle it directly in Swift. The closure already knows which call it belongs to. |
| A host presenting a sheet for a registered request | The handler captures the pending request and calls `pending.finish(with: result)`. |
| The app delegate, possibly after relaunch | Call `app.send(url)`. An active or [restored child](scenarios.md#link-an-account) matches the transaction. |

A step can call an async SDK directly. For a callback-only SDK, keep the
adapter and cancellation handling in the feature if it owns the interaction.
A request is useful when the feature delegates to a provider in the tree.
A child is useful when the operation needs its own lifetime, event handlers
or shared result.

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
point becomes ready. Restore each child once. For a live child, send the event
directly through the root. Another spawn would replace the child.

A new matcher sees the older queued events of its type when the next event
of that type arrives or when the entry point becomes ready,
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

Use `try await session.request(PresentLock())` when a feature needs the
window to unlock the app. The feature declares what it needs. The window
registers the implementation and owns the presentation code.

```swift
struct PresentLock: Request {}

struct Window: Resident {
    let present: @MainActor @Sendable (@escaping @MainActor () -> Void) -> Void
    let dismiss: @MainActor @Sendable () async -> Void

    var requests: Requests {
        .handle(PresentLock.self) { @MainActor pending in
            pending.onStop { @MainActor _ in await dismiss() }
            present { pending.finish() }
        }
    }
}
```

Hajime checks the requesting execution and then its ancestors, even during
startup. The nearest registration wins. Concurrent calls of the same type receive
independent pending requests. A missing handler throws
`RequestError.unhandled`. Register each request type once per definition.

A handler receives `PendingRequest<Input>`. Read `pending.input` for the
supplied value. To use the provider's execution too, write
`.handle(PresentLock.self) { provider, pending in … }`. For a typed result,
declare `typealias Answer` on the request and call `pending.finish(with: result)`.

## Answer and clean up

Retain the pending request in the callback or on a delegate. Releasing it
without answering ends the call with `RequestError.abandoned`. A callback
can finish on any executor. The first answer is reserved until setup returns
successfully. A setup error or withdrawal can still win during that time.
Late and duplicate answers return `false`.

Register one `pending.onStop` during setup. It runs on every outcome and can
dismiss a sheet while presentation is still in progress. The caller waits
for setup and cleanup to return. A timeout includes time queued behind a
predecessor. A request withdrawn while queued never starts its handler.
Once presentation starts, cleanup can extend beyond the timeout.
See [request cancellation](errors.md#request-cancellation).
