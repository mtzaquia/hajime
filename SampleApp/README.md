# Hajime Boot Lab

Open [SampleApp.xcworkspace](SampleApp.xcworkspace) and run **SampleApp** on an
iOS 17+ simulator. The [lab](SampleAppPackage/Sources/SampleAppFeature/ContentView.swift)
uses the parent checkout of Hajime and simulated services.

The root owns `Services`, `Access` and at most one active unlock prompt.
The services resident extracts session restoration and feature flags into
`@StepBuilder var launchInputs`. The enclosing `Parallel` runs both steps
concurrently. See [reusable steps](../docs/plans.md#reuse-steps).

The plan rows read the resident's observable [`startupProgress`](../docs/progress.md#track-work).
The trace subscribes to `progress` to record each transition. The lab gives
each step a unique name so it can match the step to its row. The rows and
trace support [`.waiting`](../docs/progress.md#recognize-a-request-waiting-for-an-answer)
for steps that call `request`. The row reads the updated phase as soon as
the last answer is accepted, even during cleanup. The lab's unlock prompt
uses an ephemeral with `Awaiting`, so it waits for an event instead.

## Compare lifetimes

1. Tap **Start boot**. The root owns a resident services child. Session restoration
   and feature flags run in parallel. The cache gets 300 ms before routing
   proceeds. **App ready** appears while that same cache step is still working.
2. Disable **Restore session**, enable **Simulate a flag load failure** and tap
   **Restart boot**. Restoration is skipped. Startup fails with the domain
   error and the trace shows **Feature flags unavailable**.
3. Disable the failure and restart. Spawning `Services` again replaces the previous
   child and waits for cleanup before the next startup. Each lifetime has its own
   timeline and progress IDs. The lab counts launches for display.
4. **Reset** stops the whole tree, clears the trace and starts with a fresh owner.

The services cycle names its first boot `Services.Start` and later attempts
`Services.Restart`. Both labels belong to the same replaceable child.
The lab filters measurements with `measurement.execution.is(Services.self)`
before switching to the main actor. It then checks the current execution ID
so a late measurement from a previous boot stays out of the new timeline.

## Route an account link

The root sends `OpenAccount` with [`unclaimed: .bufferLatest`](../docs/events.md#keep-the-latest-link).
The handler on `Services` runs after startup. It checks the link's services
ID and returns a conditional response so the account opens only when that
attempt and the current access resident are ready together.

```swift
return .handle(when: app[ready: Access.self]) { services, _ in
    guard let lab, lab.services === services else { return }
    lab.showAccount = true
    lab.append("Account opened", kind: .completed)
}
```

The conditional handler can update `lab.showAccount` directly on the main
actor. A plain `.handle { … }` written inside `.on` also inherits the main actor.

`Services` prepares routing. `Access` starts unlocked. Each lock replaces
`Access` with a resident whose startup waits for a fresh `Unlock` ephemeral.
A relock during boot keeps the same navigation waiting for the new access
attempt. See [grouped readiness](../docs/bootstrap.md#wait-for-two-residents)
for an example across two roots.

Run once to install the app. Quit it, then run this with one simulator booted.

```sh
xcrun simctl openurl booted 'hajime-sample://account'
```

On cold launch the first link starts services. Go back and open the same URL
again for a warm link. **Open account** uses the same entry point.
Unlocking sends `Unlocked()` to the root. The current lock intercepts it in
`Awaiting` even while services are starting. The lock switch reads
`hasAcceptedAnswer` on the prompt, so it updates as soon as the answer matches.
`Access` waits for the prompt’s `value` before navigation can open the account.

Enable **Lock account**, open a link, then unlock. Repeat to verify a fresh
ephemeral per lock. The lab observes the active prompt with `application[current: Unlock.self]`.
An immediate relock replaces the old prompt and navigation waits for the new
one. Send two links while locked and verify that unlocking opens the account once.
Restarting keeps the pending link at the root. The next services attempt
discards it because the lab ties each link to the original services ID.
Unlocking by itself must leave the account closed. Open a new link to continue.
Reset clears the whole tree and the lock.

## Validate

Run `swift test --package-path SampleApp/SampleAppPackage` on macOS to exercise
the lab model. The [public scenarios](../Tests/HajimeConsumerTests/AppScenarios.swift)
also cover SSO, external payments, analytics and a lock before readiness.
