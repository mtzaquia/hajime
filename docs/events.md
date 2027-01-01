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

Each definition can register at most one `.on` per event type. Matching uses the exact
runtime type. The decision runs synchronously on the main actor.

| Decision | Result |
| --- | --- |
| `.handled` | Consume immediately |
| `.handle { owner in … }` | Claim immediately, then run owned work |
| `.handle(when: app[ready: Session.self]) { owner, session in … }` | Wait to claim until the receiver and session are ready together |
| `.passed` | Continue immediately |
| `.pass { owner in … }` | Run owned work before continuing |

A trailing closure runs as owned async work. Hajime logs errors by type.
A failed pass continues if its owner survives. With ordinary sends, stopping that work ends the route.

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
before their parents. Ordinary delivery uses a snapshot. A child created by
a handler joins future routes. An initializing resident on the route holds
delivery until ready. If it stops before claiming the event, routing continues
along the original snapshot. Its replacement does not inherit the queue.

Reentrant sends through the same entry point join its queue in order. Separate
events can finish their asynchronous work in a different order.

## Keep the latest link

Send a navigation event through the execution that survives a lock. Use
`.supersede` when a newer link should replace a pending one. Put the
session requirement in the receiving window's handler.

```swift
enum Link: Sendable { case account }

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
    entry.send(link, policy: .supersede)
}
```

Here the [entry root](bootstrap.md#wait-for-two-residents) owns the window
and a separate [application root](../README.md#five-minute-start) owns the session.
The entry needs no handler. Normal matching and handler order still apply.
A root fallback that returns `.handled` claims the link, even before a window
exists. Return `.passed` to keep it available for a future handler.

- **Before a claim**, the sender keeps one pending event per exact runtime type.
  Another `.supersede` send of that type through the same execution replaces it.
  Ordinary sends stay independent. The new event gets a fresh decision, so
  different links can require different residents.
- **While starting**, a resident queues delivery. If the window is missing,
  fails or gets replaced, the event stays with the sender. A new window gets
  its own decision when ready. A handler that already passed gets no repeat
  offer. Stopping the sender clears its pending events.
- **While waiting**, only this event pauses. Other events, including unlock
  callbacks, still follow their own routes. Pass multiple `[ready:]` lookups
  separated by commas to receive their typed handles in argument order.
  A missing or replaced dependency waits for the next attempt. If its parent
  stops or Hajime detects a dependency cycle, Hajime drops the event and
  logs it as unhandled. It does not pass to a fallback.
- **At delivery**, Hajime checks readiness, claims the event and enters the
  conditional body in one main-actor turn. Put presentation there. After a
  suspension, check access again. New links leave claimed work alone.
  Replacing the receiver cancels its work without replaying the event.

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

Register one `pending.onStop` during setup. It runs on every outcome and can
dismiss a sheet while presentation is still in progress. The caller waits
for setup and cleanup to return. A timeout includes time queued behind a
predecessor. A request withdrawn while queued never starts its handler.
Once presentation starts, cleanup can extend beyond the timeout.
See [request cancellation](errors.md#request-cancellation).
