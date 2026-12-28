# Wire an app to Hajime

The [executable scenarios](../Tests/HajimeConsumerTests/AppScenarios.swift)
and [push registration tests](../Tests/HajimeConsumerTests/PushRegistrationTests.swift)
use local providers and real Hajime lifetimes. The app supplies the services.

## One entry point for deep links

```swift
let app = Hajime.start("app") { _ in
  restoreSession
  loadAccount
  prepareRouter
} events: {
  .on(URL.self) { url in
    if providers.isReturnURL(url) { return .handled }
    return .handled { navigate(to: url) }
  }
}
```

Keep the root at the scene boundary. Forward each URL from one place.

```swift
.onOpenURL { app.send($0) }
```

Active requests can claim a matching URL first. Unclaimed provider returns
end at the root. Ordinary URLs wait for routing readiness on cold launch
and reach the same handler on warm launch. If the app supports restoring
a pending transaction, [claim its cold return](events.md#restore-a-cold-return)
before falling back to rejecting it.

If a session disappears while a link waits for its startup, the link can
[continue to the root](events.md#when-a-resident-disappears). Check that the
current user can open the destination. A payment or sign-in that already
claimed its callback with `.finish` keeps that callback even on cancellation.

## Sign in with SSO

Attach the handler before presenting the external login. The provider
matches the URL to the current sign-in and supplies the exchange operation.
Keep presentation and validation in the application.

```swift
let login = app.spawn(.ephemeral("sso"), policy: .reuse) { _ in
  Step("present-sign-in") { @MainActor in try await sso.present() }
} events: {
  .on(URL.self) { url in
    if let reply = sso.match(url) {
      return .finish { try await sso.exchange(reply) }
    }
    return .pass
  }
} onStop: { @MainActor _ in
  await sso.dismiss()
}

let account = try await login.value
```

If startup itself needs this login, keep its completion independent of
`app.ready()`. Cancel the operation with `await login.stop()` if the user
dismisses the flow. A cancelled reader alone leaves it active. Make
`dismiss()` safe to call if presentation failed or the sheet already closed.

## Return from an external browser payment

Use the same URL entry point. A provider matches its own outstanding request
and passes unrelated events, including an SSO return. The payment's startup
step finishes when the browser opens. Waiting for the callback inside that
step would prevent the completion from running.

```swift
let payment = session.spawn(.ephemeral("payment"), policy: .replace) { _ in
  session.ready
  Step("open-browser") { @MainActor in try await browser.open(request.url) }
} events: {
  .on(URL.self) { url in
    if let reply = payments.match(url, for: request) {
      return .finish { try await payments.capture(reply) }
    }
    return .pass
  }
}

let receipt = try await payment.value
```

Use independent children for concurrent payments. Match their distinct request
IDs in the app. Make matching repeatable. Put one-time side effects inside
`.finish`. A matching duplicate during capture cannot trigger it twice.
If the same provider also offers an SDK callback, capture `payment` there
and call [`payment.finish(with: result)`](events.md#finish-a-specific-request).
Both paths compete for one result.

## Tell analytics about foreground and background

Forward scene transitions to `app.send(SceneEvent.foreground)` and
`app.send(SceneEvent.background)` in the app's scene adapter. Install a resident
provider once. It can finish recording before the root handles that event.

```swift
enum SceneEvent: Sendable { case foreground, background }

_ = app.spawn(.resident("analytics")) { _ in
  app.ready
  configureAnalytics
} events: {
  .on(SceneEvent.self) { event in
    switch event {
    case .foreground: return .pass { trackForeground }
    case .background: return .pass { flushAnalytics }
    }
  }
}
```

The same cycle can also [register another type](events.md#register-typed-handlers)
with a chained `.on`. Delivery cascades. Have other handlers pass these events if analytics needs
to see them. Earlier consumption stops delivery. Independent events may
overlap, so the provider owns ordering between its calls if required.

## Configure an SDK from the signed-in profile

Start a resident session on sign-in. When only the SDK needs the profile,
keep the value local to one step. A caller waiting on `session.ready()`
can use the configured SDK as soon as the wait succeeds.

```swift
let configureSDK = Step("configure-sdk") { @MainActor in
  let profile = try await profiles.load(for: userID)
  try Task.checkCancellation()
  sdk.configure(userID: profile.id)
}
let session = app.spawn(.resident("session"), policy: .replace) { _ in
  app.ready
  configureSDK
} onStop: { @MainActor _ in
  sdk.clearIdentity()
}

try await session.ready()
```

Capture the signed-in user's ID when creating the session. A failed load
skips configuration and the wait throws the original error. The cancellation
check protects against an old request returning after account replacement.
On sign-out, `await session.stop()` waits for the SDK identity to clear.
On replacement, the next session waits for the [cleanup closure](ownership.md#clean-up-on-stop)
before configuring its own user.

If several SDKs use the same profile, load it once into a session-owned
service. Follow that step with a [parallel group](plans.md) of independent
configuration steps. Give each step a name for separate progress and timing.

## Register for push notifications

There are three different lifetimes. A **resident push provider** survives
sign-out. Its **ephemeral child** waits for the first usable device token.
The **signed-in session** owns the request that attaches the device to a user.

### Install the provider once

Create the provider and its child on the main actor when building the app.
Keep the returned `available` handle so later sessions can read its success.
The app decides when to request notification permission and when to retry.

```swift
enum PushEvent: Sendable {
  case registrationFailed, retryRegistration, tokenChanged
}

let register = Step("register") { @MainActor in
  UIApplication.shared.registerForRemoteNotifications()
}
let push = app.spawn(.resident("push"), events: {
  .on(PushEvent.self) { event in
    switch event {
    case .registrationFailed: return .handled { recordRegistrationFailure }
    case .retryRegistration: return .handled { register }
    case .tokenChanged: return .pass
    }
  }
})
let available = push.spawn(.ephemeral("push-available")) { _ in
  register
}
```

The registration step returns after asking UIKit to register. Only a successful
delegate callback releases the wait. From the app delegate's failure callback,
send `app.send(PushEvent.registrationFailed)`. Send `PushEvent.retryRegistration` when the app's
retry policy permits it. Neither event ends the first-token wait.

### Forward the token from the app delegate

Call this method from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
The app's main-actor adapter holds the latest token in memory for this launch.

```swift
func didRegister(_ newToken: Data) {
  guard tokens.current != newToken else { return }
  let first = tokens.current == nil
  tokens.current = newToken
  if first { available.finish() }
  else { app.send(PushEvent.tokenChanged) }
}
```

Store the token before finishing the wait. The first success releases any waiting session.
A rotation updates the active session. Identical callbacks do nothing.

### Attach the device on each sign-in

Extend the session declaration from the profile example as shown below.
Omit `configureSDK` when the app only needs device attachment. The device
service reads `tokens.current` each time the step runs.

```swift
let associate = Step("associate-device") { @MainActor in
  try await devices.attachLatestToken(to: userID)
}
let session = app.spawn(.resident("session"), policy: .replace) { _ in
  app.ready
  configureSDK
  Background {
    available.wait
    associate
  }
} events: {
  .on(PushEvent.self) { event in
    guard case .tokenChanged = event else { return .pass }
    return .handled { associate }
  }
}
```

The session can become ready while APNs is unavailable. Sign-out cancels
that session's wait. A new session reads the same availability result and
attaches the **latest** token. Make the device service serialize and deduplicate
uploads for each user because a rotation can overlap an initial attachment.
Handle server-side disassociation in the app's sign-out flow.

An async upload already returns a result. Use a separate ephemeral child
only if attachment needs a later external confirmation.

## Hold the whole launch behind a lock

Use the [root startup parameter](bootstrap.md#use-the-starting-cycle) to
install an unlock handler before presenting the lock screen. Keep presentation
independent of routing. Send `app.send(Unlocked())` only after successful
authentication.

```swift
struct Unlocked: Sendable {}

@MainActor
func lockedApp(presentLock: @escaping @MainActor @Sendable () -> Void) -> Hajime.Cycle {
  Hajime.start("app") { app in
    Step("unlock") { @MainActor in
      let gate = app.spawn(.ephemeral("lock"), events: {
        .on(Unlocked.self) { _ in .finish {} }
      })
      presentLock()
      try await gate.value
    }
    restoreSession
    prepareRouter
  } events: {
    .on(URL.self) { url in .handled { navigate(to: url) } }
  }
}
```

The unlock handler remains reachable while the root queues ordinary events.
Dependent residents should start with `app.ready`. Keep protected work
after that dependency, including analytics if required. Independent work,
early callback matching and the lock UI remain live. A later relock uses
a [fresh access gate](events.md#reuse-a-plan-across-locks). Initialization
itself succeeds once per lifetime.
