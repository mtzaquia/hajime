# Start a resident

A resident initializes once. Keep the handle returned by `Hajime.start(Application())`
at the application or scene boundary. Dropping the root requests teardown. For an explicit
join, call `await app.stop()` outside the tree.

## Choose a readiness boundary

`spawn` registers children synchronously on the main actor. Their initialization can
overlap. A resident becomes ready once its required declarations complete. An empty
resident has no work to await. To make a child mandatory, explicitly await its readiness.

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
From the main actor omit the hop on `spawn`. Keep expensive work in a service or
an appropriately isolated operation. Step bodies and cleanup retain their isolation.

## Choose the right wait

- `try await session.ready()` follows one execution. A replacement throws `.replaced`.
- `try await app.ready(Session.self, timeout: .seconds(10))` waits for a direct child,
  including one still to be created. The original deadline spans replacements. A failed
  startup is replayed until the next registration. Stopping a child ends current waits.
  Later waits can observe the next child.
- `app[Session.self]` reads immediately, even during initialization. An absent or
  stopping child yields nil. Keyed children require `id:` for both forms of lookup.

Use a separate swappable access resident to relock. Replace it when access expires.
Observe the current handle's readiness to hide protected content. A previous successful
wait cannot revoke work already in progress. Put operations that must stop on relock
under the access resident, or revalidate access before sensitive actions.

Avoid initialization cycles. A resident waiting on an ordinary event queued behind
its own readiness can never finish. Use a [request or early interceptor](events.md).
Register an interceptor before triggering the callback. An event already queued
before registration may wait until readiness.
