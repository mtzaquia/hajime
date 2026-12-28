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

Pin [2.0.0-beta.10](https://github.com/mtzaquia/hajime/releases/tag/v2.0.0-beta.10)
in your Swift Package Manager dependencies. If you’re upgrading, see the
[migration guide](docs/migration.md) for changes from 1.1 and earlier betas.

```swift
.package(url: "https://github.com/mtzaquia/hajime.git", exact: "2.0.0-beta.10")
```

Add `.product(name: "Hajime", package: "hajime")` to your target dependencies.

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
) -> Hajime.Cycle {
  Hajime.start("app") { _ in
    Step("prepare", prepare)
  } events: {
    .on(URL.self) { url in
      .handled {
        Step("navigate") { @MainActor in open(url) }
      }
    }
  }
}
```

Call `app.send(url)` from the scene URL handler on both cold and warm launch.
Chain another [`.on` handler](docs/events.md) for each additional event type.
A cycle without a matching handler never holds up delivery.
If a child stops or is replaced while a link waits for readiness, the link
can [continue to the root](docs/events.md#when-a-resident-disappears).
Check access before opening account-specific links.

Declare shared residents once at file scope. A session stays alive until
sign-out. A payment can intercept its own callback, complete once and
share its result. Other URLs continue to the app.
The app supplies the provider and validates each callback against the request.

```swift
extension Hajime.Resident {
  static let session = Self("session")
}

let session = app.spawn(.session) { _ in
  app.ready
  loadAccount
}

let payment = session.spawn(.ephemeral("payment")) { _ in
  session.ready
  openProvider
} events: {
  .on(URL.self) { url in
    if let confirmation = provider.confirmation(for: url) {
      return .finish { try await provider.capture(confirmation) }
    }
    return .pass
  }
}

let receipt = try await payment.value
```

Both `app.spawn(.session)` and `app.spawn(.resident("session"))` reuse the
same active child. **Use `policy: .replace` when
switching accounts.** Wait for this session with `try await session.ready()`.
A feature that can follow replacements can instead ask the parent for
[a ready resident](docs/bootstrap.md#wait-for-a-resident) with
`try await app.ready(.session, timeout: .seconds(15))`.
If startup failed, even a late caller receives the original error until
another attempt starts.

For separate lifetimes, pass a string. Two calls to `session.spawn("Account")`
create two independent children. Each has its own startup, handlers and cleanup.
[Choose a policy](docs/ownership.md#choose-a-policy) explains when to share a child.

Already have a `Plan`? Pass it [directly as startup](docs/bootstrap.md#start-with-an-existing-plan)
with `Hajime.start("app", with: launch)` or `app.spawn(.session, with: restore)`.
The [startup builder](docs/bootstrap.md#use-the-starting-cycle) receives
the cycle it is starting. Use `_ in` to ignore it.
`session.spawn(…)` registers a child immediately.
[Call it inside a step](docs/bootstrap.md#spawn-a-child-inside-a-step)
when creation depends on earlier work.
If you already have a void handle, use `gate.wait` in the builder.
For a result, keep the handle. Here the SDK callback captures the pending consent
request directly. It can deliver its result from any executor.

```swift
let consent = session.spawn(.ephemeral("consent", URL.self)) { consent in
  Step("request-consent") { @MainActor in
    sdk.requestConsent { result in
      consent.finish(with: result)
    }
  }
}
let url = try await consent.value
```

For session work that finishes on its own, [submit a plan](docs/ownership.md#submit-a-plan)
from a synchronous callback with `let update = session.submit(refresh, policy: .reuse)`.
Store the handle as `Hajime.Submission`, await `try await update.value` or
use `update.wait` in another plan. The session owns the work even if you
discard the handle.
An already cancelled task can still submit or replace work. Waiting for
`update.value` in that task throws `CancellationReason.reader`.

Cycle registration and event routing run on the main actor. Steps, conditions,
completion work and cleanup preserve their declared isolation. Use
`instrumentation:` on `spawn` to [trace one branch](docs/diagnostics.md#trace-a-cycle).

At sign-out, `await session.stop()` revokes delivery and joins the whole
session subtree. Use [`onStop`](docs/ownership.md#clean-up-on-stop) to
dismiss a sheet or clear SDK identity after child cleanup. The app remains
available for the next session.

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
