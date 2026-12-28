# Wire an app to Hajime

The [executable scenarios](../Tests/HajimeConsumerTests/AppScenarios.swift)
use local providers and real Hajime lifetimes. These examples use app services
for authentication, browser presentation, analytics and navigation.

## One entry point for deep links

```swift
enum AppEvent: Sendable {
  case openURL(URL)
  case foreground
  case background
  case unlocked
}

let app = Hajime.start("app", events: AppEvent.self) {
  restoreSession
  loadAccount
  prepareRouter
} onEvent: { event in
  guard case .openURL(let url) = event else { return .pass }
  if providers.isReturnURL(url) { return .handled }
  return .handled { navigate(to: url) }
}
```

Keep the root at the scene boundary. Forward each URL from one place.

```swift
.onOpenURL { app.send(.openURL($0)) }
```

Active requests can claim a matching URL first. Unclaimed provider returns
end at the root. Ordinary URLs wait for routing readiness on cold launch
and reach the same handler on warm launch. If the app supports restoring
a pending transaction, [claim its cold return](events.md#restore-a-cold-return)
before falling back to rejecting it.

## Sign in with SSO

Attach the handler before presenting the external login. The provider
matches the URL to the current sign-in and supplies the exchange operation.
Keep presentation and validation in the application.

```swift
let login = app.spawn(.ephemeral("sso"), policy: .reuse) {
  Step("present-sign-in") { @MainActor in try await sso.present() }
} onEvent: { event in
  if case .openURL(let url) = event, let reply = sso.match(url) {
    return .finish { try await sso.exchange(reply) }
  }
  return .pass
}

let account = try await login.value
```

If startup itself needs this login, keep its completion independent of
`app.ready()`. Cancel the operation with `await login.stop()` if the user
dismisses the flow. A cancelled reader alone leaves it active.

## Return from an external browser payment

Use the same URL entry point. A provider matches its own outstanding request
and passes unrelated events, including an SSO return. The payment's startup
step finishes when the browser opens. Waiting for the callback inside that
step would prevent the completion from running.

```swift
let payment = session.spawn(.ephemeral("payment"), policy: .replace) {
  session.ready
  Step("open-browser") { @MainActor in try await browser.open(request.url) }
} onEvent: { event in
  if case .openURL(let url) = event,
     let reply = payments.match(url, for: request) {
    return .finish { try await payments.capture(reply) }
  }
  return .pass
}

let receipt = try await payment.value
```

Use independent children for concurrent payments. Match their distinct request
IDs in the app. Make matching repeatable. Put one-time side effects inside
`.finish`. A matching duplicate during capture cannot trigger it twice.

## Tell analytics about foreground and background

Forward scene transitions to `app.send(.foreground)` and
`app.send(.background)` in the app's scene adapter. Install a resident
provider once. It can finish recording before the root handles that event.

```swift
_ = app.spawn(.resident("analytics")) {
  app.ready
  configureAnalytics
} onEvent: { event in
  switch event {
  case .foreground: return .pass { trackForeground }
  case .background: return .pass { flushAnalytics }
  default: return .pass
  }
}
```

Delivery cascades. Have other handlers pass these events if analytics needs
to see them. Earlier consumption stops delivery. Independent events may
overlap, so the provider owns ordering between its calls if required.

## Hold the whole launch behind a lock

Present the lock screen independently of routing. Install a pending unlock on
the same main-actor turn as startup, before any suspension. A required step
waits for successful authentication. Send `.unlocked` only after the app
has authenticated the user.

```swift
@MainActor
func lockedApp() -> Hajime.Cycle<AppEvent> {
  var gate: Hajime.Cycle<AppEvent>.Pending<Void>?
  let app = Hajime.start("app", events: AppEvent.self) {
    Step("unlock") { @MainActor in
      guard let gate else { throw CancellationError() }
      try await gate.value
    }
    restoreSession
    prepareRouter
  } onEvent: { event in
    guard case .openURL(let url) = event else { return .pass }
    return .handled { navigate(to: url) }
  }
  gate = app.spawn(.ephemeral("lock"), onEvent: { event in
    if case .unlocked = event { return .finish {} }
    return .pass
  })
  return app
}
```

The unlock handler remains reachable while the root queues ordinary events.
Dependent residents should start with `app.ready`. Keep protected work
after that dependency, including analytics if required. Independent work,
early callback matching and the lock UI remain live. A later relock uses
a [fresh access gate](events.md#reuse-a-plan-across-locks). Initialization
itself succeeds once per lifetime.
