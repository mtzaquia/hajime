# 🚦 Hajime

[![Tests](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml/badge.svg)](https://github.com/mtzaquia/hajime/actions/workflows/tests.yml)
[![Swift 6.3](https://img.shields.io/badge/Swift-6.3-orange.svg)](https://www.swift.org/)
[![iOS 17+](https://img.shields.io/badge/iOS-17%2B-blue.svg)](Package.swift)
![Class C](https://img.shields.io/badge/class-C-orange)

<a href="https://www.buymeacoffee.com/mtzaquia" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" style="height: 30px !important;" ></a>

Hajime coordinates asynchronous work in Swift. Use a **plan** for work you
await directly. Start a **cycle** when an application or feature needs to own
work, receive events and tear down its children.

## Install

Swift 6.3 or later, iOS 17+ and macOS 14+. No package dependencies.

These guides cover **2.0.0-beta.8**. Read the [release notes](CHANGELOG.md#200-beta8)
and [migration guide](docs/migration.md) before upgrading. For apps on 1.1,
use the [stable documentation](https://github.com/mtzaquia/hajime/tree/v1.1.0#readme).

Pin the beta in your Swift Package Manager dependencies.

```swift
.package(url: "https://github.com/mtzaquia/hajime.git", exact: "2.0.0-beta.8")
```

Add `.product(name: "Hajime", package: "Hajime")` to your target dependencies.

## Five-minute start

Keep the root alive in your app. Startup runs immediately. A URL arriving
before navigation is ready queues automatically at the resident handler.

```swift
import Foundation
import Hajime

@MainActor
func makeApplication(
  prepare: @escaping @MainActor @Sendable () async throws -> Void,
  open: @escaping @MainActor @Sendable (URL) -> Void
) -> Hajime.Cycle<URL> {
  Hajime.start("app", events: URL.self) {
    Step("prepare", prepare)
  } onEvent: { url in
    .handled {
      Step("navigate") { @MainActor in open(url) }
    }
  }
}
```

Call `app.send(url)` from the scene URL handler on both cold and warm launch.
Use a central event enum instead of `URL` when the app needs more event types.

A resident session stays alive until sign-out. A payment can intercept its own
callback, complete once and share its result. Other URLs continue to the app.
The app supplies the provider and validates each callback against the request.

```swift
let session = app.spawn(.resident("session")) {
  app.ready
  loadAccount
}

let payment = session.spawn(.ephemeral("payment")) {
  session.ready
  openProvider
} onEvent: { url in
  if let confirmation = provider.confirmation(for: url) {
    return .finish { try await provider.capture(confirmation) }
  }
  return .pass
}

let receipt = try await payment.value
```

At sign-out, `await session.stop()` revokes delivery and joins the whole
session subtree. The app remains available for the next session.

## Documentation

- [App scenarios](docs/scenarios.md) cover SSO, browser payments, analytics, launch locks and deep links.
- [Configure an SDK from a profile](docs/scenarios.md#configure-an-sdk-from-the-signed-in-profile) and [register for push notifications](docs/scenarios.md#register-for-push-notifications) across sign-ins.
- [Initialize and observe a cycle](docs/bootstrap.md), give background work a readiness budget and retry startup.
- [Route events and callbacks](docs/events.md), including concurrent payments, cold returns, unlocks and token availability.
- [Choose an owner](docs/ownership.md) for plans and children, and decide when to reuse or replace pending work.
- [Compose plans](docs/plans.md) with conditions, sequential steps, parallel branches and service errors.
- [Handle failures and cancellation](docs/errors.md) using the original application error.
- [Observe progress](docs/progress.md) and [show a weighted progress bar](docs/progress.md#show-a-progress-bar).
- [Diagnose slow work](docs/diagnostics.md) with Instruments, live traces and release warnings.
- [LLM guidance](llms.txt) · [Changelog](CHANGELOG.md) · [Migration](docs/migration.md)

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
