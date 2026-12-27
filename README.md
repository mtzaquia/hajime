# 🚦 Hajime

[![Tests](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml/badge.svg)](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml)
[![Swift 6.3](https://img.shields.io/badge/Swift-6.3-orange.svg)](https://www.swift.org/)
[![iOS 17+](https://img.shields.io/badge/iOS-17%2B-blue.svg)](Package.swift)
![Class C](https://img.shields.io/badge/class-C-orange)

<a href="https://www.buymeacoffee.com/mtzaquia" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" style="height: 30px !important;" ></a>

Hajime coordinates asynchronous work in Swift. Choose the owner of the work.

| When you need to… | Use |
| --- | --- |
| Run a sequence and wait for every operation to finish | [`Plan`](docs/plans.md) |
| Initialize shared services and let other tasks wait for readiness | [`Bootstrap`](docs/bootstrap.md) |
| Share one callback result across callers, with optional work before and after | [`Resumable`](docs/resumable.md) |
| Own plans and callbacks across callers, replace work or share a pending attempt | [`Scope`](docs/scope.md) |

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
It has no package dependencies. The latest prerelease is **2.0.0-beta.6**.
See the [release notes](CHANGELOG.md#200-beta6) for changes since 1.1.0.
For 1.x, see the [stable documentation](https://github.com/mtzaquia/hajime/tree/v1.1.0#readme)
or [migrate from 1.1](docs/migration.md).

Beta.6 adds [`Hajime.unwrap(_:)`](docs/migration.md#forward-the-original-failure)
for handlers that expect the original application error. When upgrading,
[review your catch clauses](docs/migration.md#update-cancellation-handling).
Existing handlers can still compile while missing cancellation or passing a
wrapped failure to the app.

Pin the beta in your Swift Package Manager manifest.

```swift
dependencies: [
  .package(url: "https://github.com/mtzaquia/hajime.git", exact: "2.0.0-beta.6"),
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

Call `start()` again to replace the run. Pending waiters follow the new attempt.
Its first step waits for the previous run's work to return, including any
background work. Use `await boot.cancel()` to stop and join the current attempt.

## Documentation

- [Compose plans](docs/plans.md) with sequential steps, parallel branches, runtime conditions and [typed failures](docs/plans.md#declare-a-failure-type).
- [Coordinate initialization](docs/bootstrap.md), route deep links and give background work a readiness budget.
- [Resume from a callback](docs/resumable.md) for [push token availability](docs/resumable.md#start-a-request-on-first-use), bank linking or repeated unlocks.
- [Own work for a session](docs/scope.md) to coordinate launch, replace a refresh or share a pending authorization prompt.
- [Observe progress](docs/progress.md) across attempts and [show a weighted progress bar](docs/progress.md#show-a-progress-bar).
- [Diagnose slow work](docs/diagnostics.md) with Instruments, live traces and debug logs.
- [LLM guidance](llms.txt) for integrating Hajime into an app.
- [Changelog](CHANGELOG.md) and [migration from 1.1](docs/migration.md).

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
