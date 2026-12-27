# 🚦 Hajime

[![Tests](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml/badge.svg)](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml)
[![Swift 6.3](https://img.shields.io/badge/Swift-6.3-orange.svg)](https://www.swift.org/)
[![iOS 17+](https://img.shields.io/badge/iOS-17%2B-blue.svg)](Package.swift)
![Class C](https://img.shields.io/badge/class-C-orange)

<a href="https://www.buymeacoffee.com/mtzaquia" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" style="height: 30px !important;" ></a>

Hajime coordinates asynchronous work in Swift. A `Step` names one operation.
A `Plan` describes how those operations run. Choose who owns the execution.

| Owner | Start or join | When the caller cancels |
| --- | --- | --- |
| The calling task | [`try await plan.run()`](docs/plans.md) | Cancels the work and waits for it to return. |
| The application | [`boot.start()` and `try await boot.waitUntilReady()`](docs/bootstrap.md) | Stops that wait. Initialization and released background work belong to the bootstrap. |
| A session or feature | [`try await session.run(plan)`](docs/scope.md) | Stops that wait. The scope owns the work until it ends. |

For a callback, create one [`Resumable`](docs/resumable.md) per request.
Readers share the result. The first read starts any initial work, or
[`session.begin`](docs/scope.md#replace-a-pending-payment) can start it and
tie its lifetime to a scope.

For example, the same deep link can wait for a cold launch or open immediately
in a running app. Start the bootstrap once from the app and run this plan
from the [URL handler](docs/bootstrap.md#connect-a-deep-link).

```swift
let openAccount = Plan {
  bootstrap.readiness
  Step("navigate") { @MainActor in try await router.openAccount() }
}

try await openAccount.run()
```

## Install

Hajime requires Swift 6.3 or later and supports iOS 17+ and macOS 14+.
It has no package dependencies. These guides cover **2.0.0-beta.7**.
Read the [release notes](CHANGELOG.md#200-beta7) or follow the migration
guide from [1.1](docs/migration.md#upgrade-from-11) or an
[earlier beta](docs/migration.md#upgrade-from-an-earlier-beta).
For apps staying on 1.1, use the [stable documentation](https://github.com/mtzaquia/hajime/tree/v1.1.0#readme).

Pin the beta in your Swift Package Manager manifest.

```swift
dependencies: [
  .package(url: "https://github.com/mtzaquia/hajime.git", exact: "2.0.0-beta.7"),
]
```

Add the product to your target.

```swift
.target(
  name: "YourApp",
  dependencies: [.product(name: "Hajime", package: "hajime")]
)
```

## Five-minute start

Keep one coordinator for the services it prepares. Here two steps update the
same actor, so their writes are serialized. `Parallel` lets either step go
first. Routing starts only after both return.

```swift
import Hajime

actor AppServices {
  private var sessionRestored = false
  private var settingsLoaded = false
  private(set) var canRoute = false

  func restoreSession() { sessionRestored = true }
  func loadSettings() { settingsLoaded = true }
  func prepareRouting() { canRoute = sessionRestored && settingsLoaded }
}

let services = AppServices()
let boot = Bootstrap("app-launch") {
  Parallel {
    Step("restore-session") { await services.restoreSession() }
    Step("load-settings") { await services.loadSettings() }
  }
  Step("prepare-routing") { await services.prepareRouting() }
}

boot.start()
try await boot.waitUntilReady()
print(await services.canRoute) // true
```

The bootstrap owns initialization. Cancelling one waiter ends only that wait.
Call `start()` again to replace the run. Pending waiters follow the new attempt.
Its first step waits for the previous run's work to return, including any
background work. Use `await boot.cancel()` to stop and join the current attempt.

## Documentation

- [Compose plans](docs/plans.md) with sequential steps, parallel branches, runtime conditions and [service errors](docs/plans.md#compose-work-that-can-fail).
- [Coordinate initialization](docs/bootstrap.md), route deep links and give background work a readiness budget.
- [Resume from a callback](docs/resumable.md) for [push token availability](docs/resumable.md#start-a-request-on-first-use), bank linking or repeated unlocks.
- [Own work for a session](docs/scope.md) to coordinate launch, replace a refresh or share a pending authorization prompt.
- [Handle execution errors](docs/errors.md), distinguish cancellation causes and pass the original failure to an app handler.
- [Observe progress](docs/progress.md) across attempts and [show a weighted progress bar](docs/progress.md#show-a-progress-bar).
- [Diagnose slow work](docs/diagnostics.md) with Instruments, live traces and debug logs.
- [LLM guidance](llms.txt) for integrating Hajime into an app.
- [Changelog](CHANGELOG.md) and [migration guide](docs/migration.md).

## Sample app

Open [`SampleApp/SampleApp.xcworkspace`](SampleApp/SampleApp.xcworkspace) and run
the **SampleApp** scheme. Toggle session restoration or simulate a flag load
failure, then compare the step timeline and measurements across attempts.
Open `hajime-sample://account` before or after boot, then try the
[lock and unlock exercise](SampleApp/README.md#route-an-account-link).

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
