# Hajime Boot Lab

Open [SampleApp.xcworkspace](SampleApp.xcworkspace) and run **SampleApp** on
an iOS 17 or later simulator. [The lab](SampleAppPackage/Sources/SampleAppFeature/ContentView.swift)
uses the parent checkout of Hajime and simulated services.

## Compare attempts

1. Tap **Start boot**. Session restoration and flag loading overlap. The cache
   gets 300 ms before routing can proceed. Look for **App ready** while the
   two-second cache operation is still running.
2. Disable **Restore session**, enable **Simulate a flag load failure** and
   tap **Restart boot**. Session restoration is skipped and routing never runs.
   The trace shows **Feature flags unavailable** because the lab uses
   [`Hajime.unwrap(_:)`](../docs/migration.md#forward-the-original-failure)
   to recover the original error.
3. Disable the failure and restart. Compare attempt numbers, the step timeline
   and measured durations. Delays are fixed, but scheduling can vary.
4. Use **Reset** to cancel work and clear the presentation. Start again to
   reuse the coordinator.

## Route an account link

Run the app once to install it. Quit it, then open a Terminal window with
one simulator running.

```sh
xcrun simctl openurl booted 'hajime-sample://account'
```

On cold launch, the root URL handler starts initialization on demand. Go back
and open the URL again. The same [navigation plan](../docs/bootstrap.md#connect-a-deep-link)
can now pass readiness immediately. **Open account** enters the same handler.

Enable **Lock account** and tap **Open account**. Unlock to let navigation
finish. Go back and repeat to check that [each lock uses a new event](../docs/resumable.md#reuse-a-plan-across-locks).
While locked, tap **Open account** twice. Each link builds a fresh
`Plan("account-link")`. Both go through `navigation.run(link, policy: .replace)`,
so the shared [name](../docs/scope.md#choose-a-policy) lets the second replace the first. Unlock once and check that the trace records one opening.
The session scope reuses the pending unlock event. **Restart boot** ends the
navigation scope and keeps the lock. **Reset** ends both scopes and leaves
a fresh session unlocked.

To test a restart during unlock, let the first boot finish while **Lock account**
is enabled and a link is pending. Enable **Simulate a flag load failure**, tap
**Restart boot**, then unlock. The account stays closed through the failed
attempt. An explicit restart cancels pending links. Disable the failure and
restart before opening a fresh link.

## Read the trace

The lab observes `Bootstrap.state` and [step progress](../docs/progress.md).
Compare those events with [timing intervals](../docs/diagnostics.md) to
distinguish time spent waiting for readiness from the full cache duration.
A contained failure is labelled `failed (non-fatal)` in the event list.
The flag failure switch simulates a required step failure, which stops boot.
Debug builds also print `.trace` diagnostics to the Xcode console.
