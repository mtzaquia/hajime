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

**This branch documents the unreleased lifecycle API.** Use a local checkout for the examples below.

```swift
.package(path: "../Hajime")
```

Add `.product(name: "Hajime", package: "Hajime")` to your target. For the
[published beta.10](https://github.com/mtzaquia/hajime/releases/tag/v2.0.0-beta.10),
use [its guide](https://github.com/mtzaquia/hajime/tree/v2.0.0-beta.10#readme) with this dependency instead.

```swift
.package(url: "https://github.com/mtzaquia/hajime.git", exact: "2.0.0-beta.10")
```

## Five-minute start

An app restores a session, then a finite child loads a greeting. The parent owns both operations.

```swift
import Hajime

struct Application: Resident {}

struct Session: Resident, Swappable {
    let user: String

    var steps: Startup {
        Step("restore") { print("Restoring", user) }
        Step("routing") { print("Preparing navigation") }
    }
}

struct Greeting: Ephemeral {
    let user: String

    var steps: Steps<String> {
        Step("greet") { "Hello, " + user }
    }
}

@MainActor
func demo() async throws {
    let app: Execution<Application> = Hajime.start(Application())
    let session = app.spawn(Session(user: "Ada"))
    try await session.ready()
    let greeting = session.spawn(Greeting(user: session.definition.user))
    print(try await greeting.value)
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

New children are independent by default. A `Swappable` child replaces the previous execution
of its type under the same parent. Supply a stable `id` when multiple identities can coexist.
Keep that ID immutable even for class definitions. Lookup with `app[Session.self]` returns
the current execution immediately. `try await app.ready(Session.self)` follows replacements.

## Debug a lifecycle

Set `Hajime.debug = .normal` before starting the root to see startup, step timings,
requests and cleanup in Console. Use `.trace` to follow event routing and parallel
branches. The default is `.off`. See [diagnostics](docs/diagnostics.md) for log
filters, privacy and release behaviour.

## Documentation

- [Start a resident](docs/bootstrap.md) and choose when to allow access.
- [Declare work](docs/plans.md) with conditions, parallel branches and background budgets.
- [Own and replace children](docs/ownership.md) and coordinate cleanup.
- [Route events and requests](docs/events.md) through the hierarchy.
- [Resume an external flow](docs/scenarios.md) or integrate an SDK.
- [Observe progress](docs/progress.md), [handle errors](docs/errors.md) and [measure timings](docs/diagnostics.md).
- [Migrate from beta.10](docs/migration.md) or consult the [LLM guide](llms.txt).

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
