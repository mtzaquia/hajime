# Start a resident

A resident becomes ready when its required startup work succeeds. It can
keep handling events and requests until it stops. Retain the root returned
by `Hajime.start`. Dropping it requests [teardown](ownership.md#stop-and-clean-up).

## Choose a readiness boundary

Put everything required for safe use in `Startup`. If routing needs a restored
session, wait for that session inside startup. Spawning a child alone lets
the parent continue immediately.

```swift
struct Boot: Resident {
    var steps: Startup {
        Step("session") { app in
            let session = await app.spawn(Session(user: "Ada"))
            try await session.ready()
        }
    }
}
```

This example uses [the quick start's Session](../README.md#five-minute-start).
Here `await app.spawn(…)` crosses to the main actor to register the child.
`try await session.ready()` waits for its startup. An empty resident is ready
without waiting for any children. [Background](plans.md#choose-how-work-runs)
can let startup continue while a cache or other optional work finishes.

## Choose the right wait

| Question | Call | Behaviour |
| --- | --- | --- |
| Which child is active now? | `let session = app[current: Session.self]` | Returns the current resident or ephemeral immediately, including during startup. Returns `nil` if absent or stopping. |
| Did the session I started become ready? | `try await session.ready()` | Throws that attempt’s error or `CancellationReason.replaced`. |
| When can I use a ready session? | `let session = try await app[ready: Session.self]` | Returns the ready resident now or waits through failures, stops and replacements. |

Use the handle from `spawn` for required startup work so a failure reaches
the caller. Use `ready:` for a link that can wait through a failed launch
and a user-initiated retry. It also waits before creation and after an explicit
child stop. **The app still has to start the next attempt.**

By default the wait can last as long as the parent. One deadline in
`try await app[ready: Session.self, timeout: .seconds(10)]` covers every attempt.
A [timeout or reader cancellation](errors.md) ends only that reader’s wait.
Both subscripts select direct children. `current:` is [observable](ownership.md#replace-a-child).
Each returned handle stays bound to one attempt.

## Wait for two residents

A link needs an unlocked window and a ready session. If the window locks
again during session startup, the link must wait for the new unlock. Pass
both `ready:` subscripts directly to `Hajime.ready`.

```swift
struct Entry: Resident {}
struct Run: Resident {
    let unlock: @Sendable () async throws -> Void
    var steps: Startup { Step("unlock") { try await unlock() } }
}

@MainActor
func openLink(
    entry: Execution<Entry>,
    app: Execution<Application>,
    present: @MainActor (Execution<Session>) -> Void
) async throws {
    let (session, _) = try await Hajime.ready(
        app[ready: Session.self],
        entry[ready: Run.self]
    )
    present(session)
}
```

Hajime checks all the children in one main-actor turn, even across different
roots. It returns their typed handles in argument order. Reading the
subscripts separately can give you handles that were ready at different
times. Keep the lookups inside the call so Hajime can follow replacements.

- Each lookup selects a direct resident child. Repeat the same parent for siblings.
- Put `timeout: .seconds(10)` after the last lookup to bound the whole wait.
- A child can fail or stop while you wait. The app starts the next attempt.
  Closing any participating parent ends the wait with `.parentStopped`.
  Cancelling the caller ends only its wait with `.reader`.

Present synchronously on the main actor after the wait. If you suspend
again, readiness can change. For links tied to a particular account, verify
the session’s identity before opening them. See [Boot Lab](../SampleApp/README.md#route-an-account-link)
for a working example of relocking during startup.

If navigation starts with an event, the receiving resident already supplies
one readiness boundary. Use [`.handle(when:)`](events.md#keep-the-latest-link)
to declare the others in the same handler.

## Decide what should wait for unlock

If the whole app needs an unlock before it can accept ordinary events, await
the unlock request in root startup. Use a separate [access resident](scenarios.md#launch-and-relock)
when only protected work should wait. Replace that child when access expires.

Observe the current handle's readiness to hide protected content. Relocking after a
successful wait does not cancel work already in progress. Put operations that must stop on relock
under the access resident, or revalidate access before sensitive actions.

Avoid initialization cycles. A resident waiting on an ordinary event queued behind
its own readiness can never finish. A [request](events.md#request-an-answer)
can run during startup. For a return URL, register a matching `Awaiting`
before opening the provider. A [callback queued before registration](events.md#handle-a-cold-return)
may stay queued until readiness.
