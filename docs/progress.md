# Observe boot progress

`Bootstrap.progress` emits the execution phases of individual boot steps. Use
it when a loading screen, developer tool, or timeline needs more detail than the
overall lifecycle exposed by `state` and `stateUpdates`.

## Follow the latest step

Each value identifies one occurrence of a `Step`, the bootstrap attempt
that reached it, and its latest phase.

```swift
for await step in boot.progress {
  bootScreen.show(
    title: localizedTitle(for: step.name),
    phase: step.phase
  )
}
```

| Phase | Meaning |
| --- | --- |
| `.skipped` | A condition returned false. This is the only event for that occurrence. |
| `.running` | The step has started. |
| `.continuing` | The step is active in a group that released readiness. |
| `.succeeded` | The operation returned successfully. |
| `.failed` | Work failed, possibly after the step released readiness. |
| `.cancelled` | The step returned after cancellation or threw `CancellationError`. |

Cancellation can leave a step running or continuing during cooperative
cleanup. The lifecycle changes immediately. Use `await boot.cancel()`
to wait for all work to return.

`name` is the stable developer-authored diagnostic name supplied to `Step`.
Map it to localized copy before showing it to the user.

## Build a local list

The same step ID is emitted as that step changes phase. Keep the latest value
for each ID when a screen needs to render several sequential or parallel steps.

```swift
@State private var attempt: UInt64?
@State private var steps: [BootProgress] = []

var body: some View {
  List(steps) { step in
    StepRow(
      title: localizedTitle(for: step.name),
      phase: step.phase
    )
  }
  .task {
    for await step in boot.progress {
      if attempt != step.attempt {
        attempt = step.attempt
        steps.removeAll()
      }

      if let index = steps.firstIndex(where: { $0.id == step.id }) {
        steps[index] = step
      } else {
        steps.append(step)
      }
    }
  }
}
```

IDs remain stable across attempts of one `Bootstrap`, including when the same
diagnostic name appears more than once. `attempt` increments whenever `start()`
begins a replacement execution, allowing presentation to reset without
reconstructing the bootstrap or its plan.

## Understand subscription behavior

Each access to `progress` creates an independent subscription. A subscriber
joining after execution has begun first receives the latest phase of every step
already reached in the current attempt, in order of first publication, including skipped steps.
It then receives every later phase transition. Steps not yet reached do not
emit placeholder values.

Progress transitions are semantic events, so active subscriptions retain
unconsumed values in order. Cancel a subscription when its consumer disappears.
Cancelling iteration removes only that subscriber and does not cancel boot.
On replacement, existing subscribers see final events for the retiring run
before new step events. A fresh subscription replays only the latest attempt.
Releasing the `Bootstrap` requests cancellation. Progress ends after the last
step returns.

The stream is nonthrowing. A step failure appears as
`BootProgress.Phase.failed`, carrying a `Bootstrap.Failure`. A contained
failure leaves the overall state alone. Use `waitUntilReady()` when subsequent
work must suspend for readiness and receive the original error through `throw`.

## Show a progress bar

The stream has no total. Dividing by the number of rows seen so far can
show 100% as soon as the first step finishes. Use an indeterminate indicator
until [readiness](bootstrap.md#observe-initialization) if the goal is to show
when the app can open.

For a determinate indicator, choose a fixed set of milestones in the app.
For example, count a unique restore step and a routing step once each when
they succeed or are skipped. Reset on each `.booting(attempt:)` and ignore
older events during teardown. Handle failure and cancellation separately.
A released group can still be active when the app is ready.

For telemetry, [root intervals](diagnostics.md#interpret-a-measurement) expose
`stepNames.count`. This counts every declaration, including duplicates, skipped
steps and background work. An early failure can leave some of them unreached.
