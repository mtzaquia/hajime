# Route events and request capabilities

An event enters the tree at the execution you send it to. A request
starts with the execution asking for help and looks up toward the root.
The same operation can use both.

## Decide where a callback belongs

Consider a bank authorization. The SDK can deliver the very same URL in
three different ways. Follow the path by which it arrives.

| Who receives the URL? | What happens next? |
| --- | --- |
| The feature's own completion closure | Handle it directly in Swift. The closure already knows which call it belongs to. |
| A host presenting a sheet for a registered request | The handler captures the pending request and calls `pending.finish(with: result)`. |
| The app delegate, possibly after relaunch | Call `app.send(url)`. An active or [restored child](scenarios.md#link-an-account) matches the transaction. |

In the [banking example](scenarios.md#link-an-account), the request to
open the browser ends when the browser opens. The account link lives on.
It needs its own lifetime because the bank can return long after the
request has finished.

## Send an event

Forward each platform event once, usually at the root. Use `.on` to react
whenever an event reaches a handler. Use `Awaiting` when one matching event should
supply the input to the rest of an ephemeral's steps.

For example, extend the [quick start](../README.md#five-minute-start) so
the payment SDK sees app activity for as long as a transfer is active.

```swift
enum AppActivity: Sendable { case foreground, background }

extension Transfer {
    var events: Events {
        .on(AppActivity.self) { activity in
            print("Payment SDK", activity)
            return .passed
        }
    }
}

extension Session {
    var events: Events {
        .on(AppActivity.self) { activity in
            print("Session analytics", activity)
            return .handled
        }
    }
}
```

Call `app.send(AppActivity.foreground)` after spawning the transfer.
The SDK sees the event first and passes it to session analytics.
After `transfer.value` returns, only analytics sees the next event.
The transfer's `Awaiting` matcher still accepts only `BankReturn`.

Each definition can register at most one `.on` per exact runtime type.
The handler decides synchronously on the main actor. **A claim ends routing.**
Once claimed, the event cannot be replaced or replayed, even if its work
has yet to start.

| Response | When does it claim the event? | What happens next? |
| --- | --- | --- |
| `.handled` | Immediately | Delivery ends. |
| `.handle { owner in … }` | Immediately | Hajime schedules the work. |
| `.handle(when: …) { owner, session in … }` | When the receiver and session are ready together | The body starts in the same main-actor turn. |
| `.passed` | Never | The next recipient can try immediately. |
| `.pass { owner in … }` | Never | Routing waits for the work to finish. |

Inside `.on`, inline `.handle { … }` and `.pass { … }` bodies inherit the main
actor. You can update UI state directly or supply a closure isolated to
another actor. A `.handle(when:)` body always runs on the main actor so
it can start in the same turn as the readiness check.

The receiving execution owns the work. Hajime logs errors by type.
If a pass throws, routing continues if its owner survives and the event is
still pending. With `.discard`, stopping the owner during a pass ends the route.
Replacing a buffered event during `.pass { … }` ends further delivery and lets
the work already in progress finish.

`send` returns `Void`. Delivery can continue after it returns, so put
fallback navigation in the root handler. To check whether a specific
operation has accepted an answer, [observe that execution](scenarios.md#observe-answer-acceptance).

## Follow the route

1. **Match an answer.** Active `Awaiting` matchers in the receiving subtree
   run first, even during preparation. A match reserves the answer
   and consumes the event. A pass lets the next matcher try.
2. **Wait for startup if necessary.** An initializing entry point queues
   unclaimed events until it becomes ready.
3. **Run ordinary handlers.** Ephemerals go first, then residents. A handler
   can consume the event, so an ancestor is never guaranteed to see it.

Within each group, Hajime visits newer sibling subtrees first and descendants
before their parents. An initializing resident holds delivery until ready.

Reentrant sends through the same entry point join its queue in order. Separate
events can finish their asynchronous work in a different order.

### Choose what happens to unclaimed events

`send(event)` is shorthand for `send(event, unclaimed: .discard)`. Both
policies can wait for startup. The difference is whether the sender keeps
an unclaimed event for a future receiver.

Suppose the entry is ready and only its window handles links.

| When the entry receives a link | `.discard` (default) | `.bufferLatest` |
| --- | --- | --- |
| No window exists | Drop the link. | Keep it for the next window. |
| The window is starting | Wait for that window. | Wait for that window. |
| Two links arrive while startup waits for unlock | Deliver both in order when it unlocks. | Deliver only the newer link. |
| The window fails or is replaced before claiming the link | Drop the link. | Offer it to the next window. |

With `.discard`, ordinary handlers follow a snapshot of the route. If a child
stops while the event is queued, the remaining handlers on that route can
still claim it. A replacement joins future routes.

## Keep the latest link

Send the link through the execution that survives a lock. With `.bufferLatest`,
the sender keeps **one unclaimed event per exact runtime type**. Stopping
the sender clears its pending events.

```swift
enum Link: Sendable { case account, settings }

struct Window: Resident {
    let app: Execution<Application>
    let present: @MainActor @Sendable (Link, Execution<Session>) -> Void

    var events: Events {
        .on(Link.self) { link in
            .handle(when: app[ready: Session.self]) { _, session in
                present(link, session)
            }
        }
    }
}

@MainActor
func receive(_ link: Link, entry: Execution<Entry>) {
    entry.send(link, unclaimed: .bufferLatest)
}
```

Here the [entry root](bootstrap.md#wait-for-two-residents) owns the window
and a separate [application root](../README.md#five-minute-start) owns the session.
The entry needs no handler.

Suppose `entry` receives `.account` followed by `.settings`, both sent with
`.bufferLatest`. The two cases share the same event type, `Link`.

- If both arrive while the app is locked, only `.settings` opens when the
  window and session are ready.
- If `.settings` arrives after the window claims `.account`, both links are
  delivered. The second link leaves the first presentation running.

### What happens while a link is pending

- **A new `.bufferLatest` send replaces the pending link before routing.**
  Even if an `Awaiting` matcher consumes the new link, the older link is gone.
  Sends with `.discard`, other event types and sends through other executions
  leave the buffered link alone.
- **Normal routing still applies.** A root fallback that returns `.handled`
  claims the link even when no window exists. Return `.passed` to leave it
  pending. A handler that passed sees that event only once.
- **Only the pending link waits.** Unlock callbacks keep flowing. If the
  window is replaced while starting or waiting for the session, the next
  ready window makes its own decision. A new link also gets a fresh `.on`
  decision and can choose different requirements.
- **Presentation starts with both residents ready.** Hajime checks readiness,
  claims the link and enters the conditional body in one main-actor turn.
  Recheck access after suspending. Replacing the window after the claim
  cancels its work without replaying the link.

To wait for more residents, pass multiple `[ready:]` lookups separated by
commas. The body receives their handles in argument order. If a dependency
fails or is replaced, the wait follows the next attempt. If its parent stops
or Hajime detects a dependency cycle, Hajime drops the event and logs it as
unhandled. No fallback runs.

Use a dedicated `Sendable` event type. A main-actor navigation enum can be
declared `@MainActor` when its routes belong to the main actor. Keep payment
callbacks on ordinary `send` when each answer matters. The app owns identity
checks, authorization and persistence across launches.

## Handle a cold return

Register [restored children](scenarios.md#link-an-account) before the root
becomes ready. Restore each child once. For a live child, send the event
directly through the root. Another spawn would replace the child.

A new matcher sees the older queued events of its type when the next event
of that type arrives or when the entry point becomes ready,
whichever comes first. Each matcher sees an event at most once.

For example, the root receives a payment confirmation, the session restores
the payment, then a cancellation URL arrives. The payment sees the confirmation
first, even if the root is still starting. Both URLs must go through the same
entry point for this ordering. A targeted `payment.send(url)` bypasses the root's
queue. Check access in the continuation before acting on an accepted answer.

Root shutdown ends pending delivery. Handle stale provider URLs explicitly
so they cannot fall through to general navigation.

## Request an answer

A request delegates one interaction to a registered provider. For example,
an access resident can call `try await access.request(Unlock())` while the
window supplies the presentation code. See [inject native handlers](scenarios.md#inject-native-handlers)
for both sides of this example.

Hajime checks the requesting execution and then its ancestors, even during
startup. The nearest registration wins. Concurrent calls of the same type receive
independent pending requests. A missing handler throws
`RequestError.unhandled`. Register each request type once per definition.

A handler receives `PendingRequest<Input>`. Read `pending.input` for the
supplied value. To use the provider's execution too, write
`.handle(Unlock.self) { provider, pending in … }`. For a typed result,
declare `typealias Answer` on the request and call `pending.finish(with: result)`.

## Answer and clean up

Retain the pending request in the callback or on a delegate. Releasing it
without answering ends the call with `RequestError.abandoned`. A callback
can finish on any executor. The first answer is reserved until setup returns
successfully. A setup error or withdrawal can still win during that time.
Late and duplicate answers return `false`.

If setup returns successfully with the request still open, the calling step
reports [`.waiting`](progress.md#recognize-a-request-waiting-for-an-answer).
An answer reserved during setup skips this phase. Once a waiting request's
answer is accepted, it immediately stops counting toward the step's wait,
even while its cleanup is pending.

Register one `pending.onStop` during setup. It runs on every outcome and can
dismiss a sheet while presentation is still in progress. The caller waits
for setup and cleanup to return. A timeout includes time queued behind a
predecessor. A request withdrawn while queued never starts its handler.
Once presentation starts, cleanup can extend beyond the timeout.
See [request cancellation](errors.md#request-cancellation).
