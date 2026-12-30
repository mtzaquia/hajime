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

## Handle an SDK callback at the call site

**Unreleased.** When only the feature imports the SDK, supply its handler directly.
Capture the SDK and its inputs in the closure. The session owns this interaction.
There is no `Request` type to declare and the call bypasses handler lookup.

```swift
@MainActor protocol BankSheet {
    func present(completion: @escaping @Sendable (Result<String, any Error>) -> Void)
    func dismiss() async
}

@MainActor
func signIn(session: Execution<Session>, sheet: any BankSheet) async throws -> String {
    try await session.request(key: "login") { @MainActor pending in
        pending.onStop { @MainActor _ in await sheet.dismiss() }
        sheet.present { result in pending.finish(with: result) }
    }
}
```

Await dismissal inside the hook so the caller can safely present the next sheet.

Here the function's `String` return type provides the answer type. Swift can also
infer it from a single SDK callback. In a longer handler, give the receiving
variable a type, such as `let token: String = try await session.request { … }`.
For a callback with no value, use `pending.finish()` directly.

```swift
@MainActor
func confirm(session: Execution<Session>, window: Window) async throws {
    try await session.request { @MainActor pending in
        window.present { pending.finish() }
    }
}
```

For work that must outlive a caller, serve multiple readers or resume after relaunch,
[spawn an ephemeral](scenarios.md) instead.

### Choose a key

Omit `key:` for independent calls. If only one login sheet can be visible, give
each attempt the same stable key. The key can be any `Hashable & Sendable` value.
Hajime matches the **execution and key**. On the same session, a confirmation
returning `Void` can replace a sign-in returning `String` if both use the same key.
Use distinct keys for interactions that can coexist. Other sessions can reuse
the key independently.

The last call registered wins. It withdraws the previous pending call with
`.replaced` and waits for its handler and cleanup before presenting. If a third
call arrives during dismissal, the second handler never starts. The third still
waits for dismissal. A handler or cleanup that tries to replace itself throws
`DependencyCycle`.

## Answer and clean up

Both forms use the same responder. Retain it in the callback. If you need to
store one, use `PendingRequest<PresentLock>` for a registered handler or
`RequestResponder<Void, String>` for the local sign-in example. Call `finish()` for
a void answer or `finish(with:)` for a result, from any executor. The first call
reserves the answer. Later calls and callbacks after withdrawal return `false`.
An answer received during setup remains provisional until the handler returns
successfully. A setup error or withdrawal can still end the request. Once the
answer becomes final, cancellation during cleanup cannot change it.

Register one `pending.onStop { outcome in … }` during setup. It runs on every
outcome. Cancellation can start cleanup while the handler is still running,
for example when dismissing a sheet lets the handler return. The caller waits
for both, even if the handler registers cleanup as it handles cancellation.

`timeout:` includes time queued behind a previous execution or request. A call
that expires or is cancelled while queued returns without starting its handler.
Once the handler starts, cleanup can extend beyond the timeout.
See [which cancellation reason wins](errors.md#request-cancellation).
