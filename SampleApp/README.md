# Hajime Boot Lab

Open [SampleApp.xcworkspace](SampleApp.xcworkspace) and run **SampleApp** on an
iOS 17+ simulator. The [lab](SampleAppPackage/Sources/SampleAppFeature/ContentView.swift)
uses the parent checkout of Hajime and simulated services.

The root owns a swappable services resident and independent unlock prompts.
The services resident extracts session restoration and feature flags into
`@StepBuilder var launchInputs`. The enclosing `Parallel` runs both steps
concurrently. See [reusable steps](../docs/plans.md#reuse-steps).

## Compare lifetimes

1. Tap **Start boot**. The root owns a resident services child. Session restoration
   and feature flags run in parallel. The cache gets 300 ms before routing
   proceeds. **App ready** appears while that same cache step is still working.
2. Disable **Restore session**, enable **Simulate a flag load failure** and tap
   **Restart boot**. Restoration is skipped. Startup fails with the domain
   error and the trace shows **Feature flags unavailable**.
3. Disable the failure and restart. The child conforms to `Swappable` so old work
   finishes cleanup before the next startup. Each lifetime has its own
   timeline and progress IDs. The lab counts launches for display.
4. **Reset** stops the whole tree, clears the trace and starts with a fresh owner.

The services cycle names its first boot `Services.Start` and later attempts
`Services.Restart`. Both labels belong to the same replaceable child.
The lab filters measurements with `measurement.execution.is(Services.self)`
before switching to the main actor. It then checks the current execution ID
so a late measurement from a previous boot stays out of the new timeline.

## Route an account link

Run once to install the app. Quit it, then run this with one simulator booted.

```sh
xcrun simctl openurl booted 'hajime-sample://account'
```

On cold launch the first link starts services. The resident queues delivery
until navigation is ready. Go back and open the same URL again for a warm link.
**Open account** uses the same entry point. Services handle `OpenAccount`.
Unlocking sends `Unlocked()` to the root. The current lock intercepts it in
`Awaiting` even while services are starting. The lock switch reads
`hasAcceptedAnswer` on the prompt, so it updates as soon as the answer matches.
Navigation already waiting on that prompt still awaits its `value`. The [banking scenario](../Tests/HajimeConsumerTests/AppScenarios.swift)
also restores an outstanding operation before readiness and sends the same URL
through the root on cold and warm starts.

Enable **Lock account**, open a link, then unlock. Repeat to verify a fresh
ephemeral per lock. Services spawn a swappable navigation ephemeral that reads the current lock.
Restarting cancels navigation waiting under the previous services execution.
Unlocking by itself must leave the account closed. Open a new link to continue.
Reset clears the whole tree and the lock.

The lock is shared by multiple link deliveries, so it remains an ephemeral.
For a sheet owned by a single caller, see the [caller-handled request example](../docs/events.md#handle-an-sdk-callback-at-the-call-site)
and its [executable tests](../Tests/HajimeConsumerTests/CallerHandledRequestTests.swift).

## Validate

Run `swift test --package-path SampleApp/SampleAppPackage` on macOS to exercise
the lab model. The [public scenarios](../Tests/HajimeConsumerTests/AppScenarios.swift)
also cover SSO, external payments, analytics and a lock before readiness.
