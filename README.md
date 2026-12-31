# 🚦 Hajime

[![Tests](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml/badge.svg)](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml)
[![Swift 6.3](https://img.shields.io/badge/Swift-6.3-orange.svg)](https://www.swift.org/)
[![iOS 17+](https://img.shields.io/badge/iOS-17%2B-blue.svg)](Package.swift)
![Class C](https://img.shields.io/badge/class-C-orange)

<a href="https://www.buymeacoffee.com/mtzaquia" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" style="height: 30px !important;" ></a>

Hajime coordinates application and feature lifetimes in Swift. A **resident** starts services and stays ready. An **ephemeral** finishes with a value. Both can own children, receive events and request capabilities from the surrounding hierarchy.

- Start required work in order or in parallel. Give background work a readiness budget.
- Replace an authenticated session and join its entire subtree before beginning new work.
- Route early callbacks and resume a suspended operation after a cold launch.
- Observe each execution's state, step progress and timing.

## Install

Swift 6.3 or later, iOS 17+ and macOS 14+. No package dependencies.

Pin [Hajime 2.0.0-beta.12](https://github.com/mtzaquia/hajime/releases/tag/v2.0.0-beta.12)
in your Swift package dependencies.

```swift
.package(url: "https://github.com/mtzaquia/hajime.git", exact: "2.0.0-beta.12")
```

Add `.product(name: "Hajime", package: "hajime")` to your target. Upgrading
from 1.1.0? Start with the [migration guide](docs/migration.md).

This guide describes the checkout, including unreleased replacement rules.
For the pinned version, use the [beta.12 guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.12/README.md).

## Five-minute start

The app starts a session, then waits for a bank to confirm a transfer. The app
forwards every return event to the root. Only the matching transfer accepts it.

```swift
import Hajime

struct Application: Resident {}

struct Session: Resident {
    let user: String

    var steps: Startup {
        Step("restore") { print("Restoring", user) }
        Step("routing") { print("Preparing navigation") }
    }
}

struct BankReturn: Sendable {
    let transferID: Int
    let receipt: String
}

struct Transfer: Ephemeral {
    let id: Int

    var steps: Steps<String, BankReturn> {
        Awaiting { event in
            event.transferID == id ? .handled(event.receipt) : .pass
        } then: { receipt in
            Step("receipt") { receipt }
        }
    }
}

@MainActor
func demo() async throws {
    let app: Execution<Application> = Hajime.start(Application())
    let session = app.spawn(Session(user: "Ada"))
    try await session.ready()
    let transfer = session.spawn(Transfer(id: 42))
    // Simulate two verified callbacks arriving through the app delegate.
    app.send(BankReturn(transferID: 7, receipt: "unrelated"))
    app.send(BankReturn(transferID: 42, receipt: "accepted"))
    print(try await transfer.value)  // accepted
    await app.stop()
}
```

`spawn` returns once registered. From another actor, `await app.spawn(...)` waits for the actor hop.
Use `ready()` to wait for startup or `value` to wait for completion and cleanup.
In a real app, retain the root at your application or scene boundary.

Hajime builds `steps` on the main actor. Each operation keeps its own isolation.
Extract [reusable steps](docs/plans.md#reuse-steps) with `@StepBuilder`.
Use [`.when`](docs/plans.md#choose-when-to-evaluate-a-condition) for conditions
that depend on earlier steps, such as whether session restoration succeeded.

**Each parent has at most one active child of each concrete type.** Spawning
another `Session` replaces the current session and stops its subtree. Spawning
another `Transfer` under that session replaces the transfer, even with a
different transaction ID. Use the ID to match callbacks. Separate roots and
different parents [own their children independently](docs/ownership.md).

Read `app[Session.self]` for the current handle or `try await app.ready(Session.self)`
to follow replacements until ready.

### Choose how to run an interaction

**Start with plain Swift.** A step already belongs to its cycle. Call the
service directly. An SDK callback can stay a callback when the feature owns
the result and cleanup.

| In a bank transfer | Use |
| --- | --- |
| The feature loads a quote or receives an SDK completion directly | An ordinary Swift call or callback |
| The feature needs the host to unlock the app and waits for one answer | [`try await access.request(Unlock())`](docs/events.md#request-an-answer). The nearest registered handler answers. |
| The transfer must keep listening after the screen closes | [`session.spawn(Transfer(id: 42))`](docs/ownership.md). Cancelling a reader leaves the child running. |
| A return arrives at the app delegate and the app needs to find its recipient | [`app.send(event)`](docs/events.md#send-an-event). The transfer can intercept it. |

**Cancelling the caller withdraws a pending request. Cancelling a reader of
a child's `value` leaves the child alive.** A session ending stops both.

When shared code owns startup and the native app owns presentation,
[inject the native handlers](docs/scenarios.md#inject-native-handlers) through
the root's initializer. The shared root adds its own handlers to that collection.

## Handle a return URL

Call `app.send(url)` on both cold and warm launches. Use `Steps<Output, URL>`
and a final `Awaiting { … } then: { … }` to match a return and continue once.
For a saved operation, `session.spawn(operation, from: .awaiting)` starts a fresh
execution that skips preparation. Restore once before root readiness. Spawning
again replaces the wait. The same matcher handles cold and warm returns.
See the [banking example](docs/scenarios.md#link-an-account).

On `main`, [observe `hasAcceptedAnswer`](docs/scenarios.md#observe-answer-acceptance)
on a split ephemeral to hide a prompt as soon as its answer is accepted.
Await `value` for the final result. This property is unreleased.

## Debug a lifecycle

Set `Hajime.debug = .normal` before starting the root to see step timings,
requests and cleanup in Console. Use `.trace` to follow event routing and parallel
branches. The default is `.off`.

Filter [measurements](docs/diagnostics.md#measure-intervals) with
`measurement.execution.is(Session.self)` to follow sessions across replacements.
Override [`Cycle.name`](docs/diagnostics.md#name-an-execution) to
label different uses of one definition in logs and traces.

## Documentation

- [Start a resident](docs/bootstrap.md) and choose when to allow access.
- [Declare work](docs/plans.md) with conditions, parallel branches and background budgets.
- [Own and replace children](docs/ownership.md) and coordinate cleanup.
- [Route events and requests](docs/events.md) through the hierarchy.
- [Resume an external flow](docs/scenarios.md) or integrate an SDK.
- [Observe progress](docs/progress.md), [handle errors](docs/errors.md) and [measure timings](docs/diagnostics.md).
- Consult the [LLM guide](llms.txt) for API choices and examples.

## Sample app

Open [SampleApp/SampleApp.xcworkspace](SampleApp/SampleApp.xcworkspace).
The [Boot Lab](SampleApp/README.md) demonstrates startup, replacement, locked navigation, failure and reset.

## License

Copyright (c) 2026 @mtzaquia

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
