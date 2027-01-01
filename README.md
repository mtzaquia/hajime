# 🚦 Hajime

[![Tests](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml/badge.svg)](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml)
[![Swift 6.3](https://img.shields.io/badge/Swift-6.3-orange.svg)](https://www.swift.org/)
[![iOS 17+](https://img.shields.io/badge/iOS-17%2B-blue.svg)](Package.swift)
![Class C](https://img.shields.io/badge/class-C-orange)

<a href="https://www.buymeacoffee.com/mtzaquia" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" style="height: 30px !important;" ></a>

Hajime coordinates startup and routes app events through a tree of Swift
lifecycles. A session can prepare navigation, a transfer can temporarily
intercept its bank callback, and signing out can stop both together.

**Choose who owns the work first.** A `Resident` becomes ready and stays
alive, like the app or a signed-in session. An `Ephemeral` runs to a result,
like a transfer. Both can receive events, ask for help and own children.
An `Execution` is the handle for one run of either definition.

## Choose how to run an interaction

Start with plain Swift. If a feature already knows which SDK to call and
which operation owns the callback, keep that code together. A call awaited
inside a step already runs as part of that step.

| What do you need? | Use | Example |
| --- | --- | --- |
| Order work inside one lifetime | [`Step`, `Parallel`, `Background`](docs/plans.md) | Restore the session before loading a profile. Give cache warming 300 ms before startup continues. |
| Keep a service available after startup | [`Resident` and `ready()`](docs/bootstrap.md) | Hold navigation until routes are installed. |
| Run a finite operation with its own lifetime | [`spawn` an `Ephemeral`](docs/ownership.md) | Keep a transfer alive after its screen closes. Await its `value` from another screen. |
| Ask a registered provider for one answer | [`request`](docs/events.md#request-an-answer) | Ask the native app to present an unlock screen. |
| Deliver something that happened | [`send` and `.on`](docs/events.md#send-an-event) | Let a temporary SDK session see a foreground event and pass it on. |
| Keep the newest pending link | [`send(link, unclaimed: .bufferLatest)` and `.handle(when:)`](docs/events.md#keep-the-latest-link) | Open the account when the window and session are ready together. |
| Continue a specific operation when an event matches | [`Awaiting` inside an ephemeral](docs/scenarios.md#link-an-account) | Accept the return URL for this transfer and finish it once. |

**What if the caller goes away?** Cancelling a task awaiting a request
withdraws the pending interaction. Cancelling a task awaiting a child's
`value` leaves the child running. Ending the owning session stops both.

## Install

Swift 6.3 or later, iOS 17+ and macOS 14+. No package dependencies.

Pin [Hajime 2.0.0-beta.13](https://github.com/mtzaquia/hajime/releases/tag/v2.0.0-beta.13)
in your Swift package dependencies. This branch includes unreleased labelled subscripts,
`Hajime.ready`, `startupProgress`, the `.waiting` step phase, `send(_:unclaimed:)` and
response names. For the pinned package, use the
[beta.13 examples](https://github.com/mtzaquia/hajime/tree/v2.0.0-beta.13#five-minute-start)
and [readiness guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.13/docs/bootstrap.md).

```swift
.package(url: "https://github.com/mtzaquia/hajime.git", exact: "2.0.0-beta.13")
```

Add `.product(name: "Hajime", package: "hajime")` to your target. Upgrading
from 1.1.0? Start with the [migration guide](docs/migration.md).

## Five-minute start

Forward both bank callbacks to the app. The root handles a stale callback
for transfer 7. The live transfer intercepts its own callback for 42 before
the root handler sees it.

```swift
import Hajime

struct Application: Resident {
    var events: Events {
        .on(BankReturn.self) { _ in
            print("No matching transfer")
            return .handled
        }
    }
}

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
            event.transferID == id ? .handled(event.receipt) : .passed
        } then: { receipt in
            Step("receipt") { receipt }
        }
    }
}

@MainActor
func demo() async throws {
    let app = Hajime.start(Application())
    try await app.ready()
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

The app sends each event **once**. The transfer chooses which event to take.
When it ends, its handler disappears. The root keeps handling future events.

Keep the root at the application or scene boundary. `start` and `spawn` return
after registration. Use `ready()` for required startup work and `value` for a
finite result after cleanup. From another actor, `await app.spawn(…)` waits
for the main-actor hop.

[Choose the right wait](docs/bootstrap.md#choose-the-right-wait) for your caller.

- `app[current: Session.self]` reads the active child immediately, even during startup.
- `session.startupProgress` lets a view [observe each startup step](docs/progress.md#track-work),
  including a step [waiting for a request answer](docs/progress.md#recognize-a-request-waiting-for-an-answer).
- `try await session.ready()` waits for that attempt and reports its failure.
- `try await app[ready: Session.self]` waits for a ready resident across retries and replacements.
- `try await Hajime.ready(app[ready: Session.self], entry[ready: Run.self])` waits for
  [both residents to be ready together](docs/bootstrap.md#wait-for-two-residents).

**One parent owns one active child per concrete type.** Spawning another
`Transfer` under this session replaces the first, even with a different
transaction ID. Use the ID to match callbacks. [Choose a parent](docs/ownership.md)
based on when the work should stop.

## Documentation

- [Start a resident](docs/bootstrap.md) and decide what readiness means for navigation and access.
- [Declare steps](docs/plans.md), reuse them, evaluate conditions and run independent work concurrently.
- [Own and replace children](docs/ownership.md) and join cleanup on sign-out.
- [Route events and requests](docs/events.md) and decide who should receive a callback.
- [Inject native handlers and restore a bank link](docs/scenarios.md) on cold and warm starts.
- [Observe progress](docs/progress.md), [handle errors](docs/errors.md) and [trace execution](docs/diagnostics.md) with `Hajime.debug` or instrumentation.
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
