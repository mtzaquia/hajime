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

| Question | Call | On replacement |
| --- | --- | --- |
| Which session is active right now? | `app[Session.self]` | Returns the new handle immediately, including during startup. Returns `nil` if absent or stopping. |
| Did the session I started become ready? | `try await session.ready()` | A pending wait throws `CancellationReason.replaced`. |
| When can I use the current session? | `try await app.ready(Session.self)` | Waits for creation and follows replacements. Returns the ready child. |

The parent lookup covers direct resident children. A timeout such as
`app.ready(Session.self, timeout: .seconds(10))` spans all replacements.
Failed startup is replayed until the next registration. Explicitly stopping
a child ends current waits. Subsequent calls wait for a new child.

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
