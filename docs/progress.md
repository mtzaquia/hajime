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
| `.cancelled` | The step returned after cancellation or reported Swift or Hajime cancellation. |

Cancellation can leave a step running or continuing during cooperative
cleanup. The lifecycle changes immediately. Use `await boot.cancel()`
to wait for all work to return.

`name` is the stable developer-authored diagnostic name supplied to `Step`.
Map it to localized copy before showing it to the user.

## Build a local list

For a timeline, keep the latest phase for each step ID. The list below
keeps the previous attempt visible through teardown until the first event of
the new attempt arrives. For a list that resets immediately, use the same
attempt filtering and view identity as the [weighted bar](#show-a-progress-bar).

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
`BootProgress.Phase.failed`, carrying a `Hajime.Failure`. A contained
failure leaves the overall state alone. For dependent work, await
`boot.waitUntilReady()`. A failed attempt [throws its original error](errors.md).
Inspect `failure.error` on the step for the application error.

## Report non-fatal failures

`step.isNonFatalFailure` is true only for a failed step whose group already
released readiness. A replayed failure
has the same classification, even if the subscriber never saw `.continuing`.

```swift
for await step in boot.progress where step.isNonFatalFailure {
  if case .failed(let failure) = step.phase {
    print("Attempt \(step.attempt) · \(step.name) · \(failure.errorType)")
  }
}
```

The flag is false for every other event, including cancellation. Check
`.failed` first when reporting both kinds of failure. Use `(attempt, id)` to
deduplicate reports if your observer resubscribes. For a snapshot of the
current attempt, read `boot.nonFatalFailures`. It resets on start.

## Count steps and identify final phases

`boot.stepCount` counts declared step occurrences, including duplicate names,
nested steps, background work and steps with `.when` conditions. A builder
`if` that excludes a step at construction leaves it out of the count.
The total stays fixed across attempts, even if a failure prevents an attempt
from reaching every step. For a live count of started steps, keep the
distinct IDs of non-skipped events per attempt. A later subscriber may
see only the final phase of a step. For telemetry, you can also
[count step intervals](diagnostics.md#count-started-steps).

To record final outcomes, filter the existing stream.

```swift
for await step in boot.progress where step.phase.isTerminal {
  recordOutcome(id: step.id, attempt: step.attempt, phase: step.phase)
}
```

`.skipped`, `.succeeded`, `.failed` and `.cancelled` are terminal. Both
`.running` and `.continuing` mean work is still in flight. A late subscriber
can receive a terminal phase during replay. Use the attempt and step ID
together to avoid counting the same outcome twice across subscriptions.

## Show a progress bar

Choose weights in the app when steps differ in cost. Here the database
accounts for 75 of 100 points. The app gives full credit for a skipped
milestone because no more work is needed for it. It gives no credit for
failure or cancellation. Background work has no weight in this example.

```swift
import Hajime
import SwiftUI

struct BootProgressBar: View {
  let boot: Bootstrap
  let attempt: UInt64

  private let weights: [String: Double] = [
    "configuration": 5,
    "session": 10,
    "database": 75,
    "routing": 10,
  ]

  @State private var completed: Set<String> = []

  var body: some View {
    let earned = completed.compactMap { weights[$0] }.reduce(0, +)
    ProgressView(value: earned, total: weights.values.reduce(0, +))
      .task {
        for await step in boot.progress where step.attempt == attempt {
          switch step.phase {
          case .succeeded, .skipped:
            completed.insert(step.name)
          case .running, .continuing, .failed, .cancelled:
            break
          }
        }
      }
  }
}
```

Show the bar while booting. Give each attempt its own view identity so a
restart clears the previous result immediately. Filtering by attempt ignores
late events from the previous run.

```swift
if case .booting(let attempt) = boot.state {
  BootProgressBar(boot: boot, attempt: attempt)
    .id(attempt)
}
```

Use a unique name for each weighted milestone and declare it on every run.
The set makes replay safe and counts each name once. If several steps share
a name, the first success or skip would earn all its points. For a list of
individual occurrences, [key by step ID](#build-a-local-list).

Treat the bar as an estimate. Use [bootstrap state](bootstrap.md#observe-initialization)
to present success, failure or cancellation. Use `waitUntilReady()` to decide
when dependent work can start.
