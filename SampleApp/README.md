# Hajime Boot Lab

Open [SampleApp.xcworkspace](SampleApp.xcworkspace) and run **SampleApp** on an
iOS 17+ simulator. The [lab](SampleAppPackage/Sources/SampleAppFeature/ContentView.swift)
uses the parent checkout of Hajime and simulated services.

The lab uses the inline startup builder because the cache runs in
`Background`. For startup that fits in a `Plan`, see
[starting with an existing plan](../docs/bootstrap.md#start-with-an-existing-plan).

## Compare lifetimes

1. Tap **Start boot**. The root owns a resident services child. Session restoration
   and feature flags run in parallel. The cache gets 300 ms before routing
   proceeds. **App ready** appears while that same cache step is still working.
2. Disable **Restore session**, enable **Simulate a flag load failure** and tap
   **Restart boot**. Restoration is skipped. Startup fails with the domain
   error and the trace shows **Feature flags unavailable**.
3. Disable the failure and restart. The child uses `.replace` so old work
   finishes cleanup before the next startup. Each lifetime has its own
   timeline and progress IDs. The lab counts launches for display.
4. **Reset** stops the whole tree, clears the trace and starts with a fresh owner.

The lab declares `.appLaunch` with `Self("app-launch")` so each restart
replaces the shared services child. A string alone would create another
independent child. The timeline uses `current.ready()` for the selected attempt.
[Parent-side readiness](../docs/bootstrap.md#wait-for-a-resident) with
`application.ready(.appLaunch)` follows replacements and reports a startup
failure even when the caller arrives after cleanup.

## Route an account link

Run once to install the app. Quit it, then run this with one simulator booted.

```sh
xcrun simctl openurl booted 'hajime-sample://account'
```

On cold launch the first link starts services. The resident queues delivery
until navigation is ready. Go back and open the same URL again for a warm link.
**Open account** uses the same entry point. Services handle `OpenAccount`.
Unlocking calls `finish()` directly on the current lock, so it works even
while services are starting.

Enable **Lock account**, open a link, then unlock. Repeat to verify a fresh
ephemeral per lock. The navigation plan looks up the current gate at execution.
The handler calls `services.submit("account-link", policy: .replace)`
synchronously. It discards the [`Hajime.Submission`](../docs/ownership.md#submit-a-plan)
because services own the work. A second link while locked replaces the
waiting plan before the handler returns.

Try **Restart boot** while a link waits for unlock. Services already returned
`.handled`, so replacing them cancels the navigation plan without replaying
the link. The root keeps the lock alive. A link still [queued for readiness](../docs/events.md#when-a-resident-disappears)
could reach another original handler, but only services handle `OpenAccount` here. Unlocking alone
must not open an old link. Open a new link after the replacement is ready.
Use **Reset** to clear the lock too.

This control protects account access after launch. For a lock created
inside a startup step, see [the launch lock scenario](../docs/scenarios.md#hold-the-whole-launch-behind-a-lock).
The sample looks up the current lock on each navigation because a saved
`gate.wait` step would keep referring to the first lock.

## Validate

Run `swift test --package-path SampleApp/SampleAppPackage` on macOS to exercise
the lab model. The [public scenarios](../Tests/HajimeConsumerTests/AppScenarios.swift)
also cover SSO, external payments, analytics and a lock before readiness.
