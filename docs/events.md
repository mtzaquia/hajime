# Events, requests and operations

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

Use `request` when a cycle needs a capability supplied by its host. Hajime
searches the requesting execution and then its ancestors, even during startup.
The nearest registration wins. Register each request type once per definition.

```swift
struct PresentLock: Request {}

struct OpenPage: Request {
    typealias Answer = Bool
    let path: String
}

struct Window: Resident {
    let present: @MainActor @Sendable (@escaping @MainActor () -> Void) -> Void
    let open: @MainActor @Sendable (String) async throws -> Bool

    var requests: Requests {
        .handle(PresentLock.self) { @MainActor reply in
            present { reply.finish() }
        }
        .handle(OpenPage.self) { request, reply in
            let opened = try await open(request.path)
            reply.finish(with: .success(opened))
        }
    }
}
```

A step can call `try await owner.request(PresentLock())` or
`let opened = try await owner.request(OpenPage(path: "/profile"))`.

The last argument is always the reply (unreleased).

| Arguments | Available values |
| --- | --- |
| `reply` | Reply only |
| `request, reply` | Typed input and reply |
| `provider, request, reply` | The provider’s cycle execution, typed input and reply |

The provider can use its own children to fulfill the request. The requesting
cycle and calling task own the wait. See the [access gate](../Tests/HajimeConsumerTests/AppScenarios.swift).

## Perform work locally

**Unreleased.** Use `perform` when the caller already knows how to do the work.
The calling task and cycle share ownership, just as they do for a request.
Return a value from an async closure, or take a [reply](#handle-an-sdk-callback-at-the-call-site)
when an SDK supplies a callback.

```swift
func refresh(
    session: Execution<Session>,
    load: @escaping @Sendable () async throws -> String
) async throws -> String {
    try await session.perform(key: "refresh", timeout: .seconds(10)) {
        try await load()
    }
}
```

## Handle an SDK callback at the call site

Capture inputs directly and retain the reply in the callback. A local operation
needs no request declaration or handler lookup.

```swift
@MainActor protocol BankSheet {
    func present(completion: @escaping @Sendable (Result<String, any Error>) -> Void)
    func dismiss() async
}

@MainActor
func signIn(session: Execution<Session>, sheet: any BankSheet) async throws -> String {
    try await session.perform(key: "login") { @MainActor reply in
        reply.onStop { @MainActor _ in await sheet.dismiss() }
        sheet.present { result in reply.finish(with: result) }
    }
}

@MainActor
func confirm(session: Execution<Session>, window: Window) async throws {
    try await session.perform { @MainActor reply in
        window.present { reply.finish() }
    }
}
```

The return type of `signIn` supplies the answer type. Swift can also infer the type
from a single SDK callback. In a longer handler, give the receiving variable a
type, such as `let token: String = try await session.perform { reply in … }`.

### Choose a key

Omit `key:` for independent operations. Both forms of `perform` match by
**execution and key**. A key can be any stable `Hashable & Sendable` value.
On one session, an async call can replace a pending callback even if their
answer types differ. Other sessions can reuse that key independently.
Cycle IDs and operation keys are separate.

The last registered call wins. It cancels the previous pending operation with
`.replaced` and waits for its work and cleanup before starting. If a third
call arrives during dismissal, the second handler never starts. The third still
waits for dismissal. Trying to replace an operation from inside its own handler
or cleanup throws `DependencyCycle`.

## Answer and clean up

Registered handlers and callback operations both receive a `Reply<Answer>`,
an alias for `Execution<Result<Answer, any Error>>`. Retain the reply in the SDK
callback or store it on a delegate, for example as `var login: Reply<String>?`.
Releasing the last unanswered reply ends the call with `RequestError.abandoned`.

- Call `finish()` for a void answer or `finish(with:)` for a result from any executor.
  The first call reserves the answer. Late or duplicate calls return `false`.
- An answer during setup remains provisional until the handler returns successfully.
  A setup error or withdrawal can still end the call. Once the answer becomes final,
  cancellation during cleanup cannot change it.
- Register one `reply.onStop { outcome in … }` during setup. It runs on every
  outcome. Dismissal can start while the handler is still running. The caller waits
  for both, even if cleanup was registered during cancellation.
- Read `outcome` and `isTerminal` on the main actor. The outcome becomes available
  when teardown begins. The reply becomes terminal after cleanup. Calling
  `await reply.stop()` withdraws only this interaction and waits for cleanup
  unless called from inside the interaction.

A reply has no children, startup steps or event handlers. A timeout includes
time spent waiting for previous work to stop. If it expires while queued, the
handler never starts. Once work starts, cooperative cancellation and cleanup
can extend beyond the timeout. See [cancellation precedence](errors.md#request-cancellation).
