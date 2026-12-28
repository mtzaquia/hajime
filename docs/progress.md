# Observe boot progress

`cycle.progress` emits the execution phases of individual boot steps. Use
it when a loading screen, developer tool, or timeline needs more detail than the
overall lifecycle exposed by `state` and `stateUpdates`.

When a [step creates a child](bootstrap.md#spawn-a-child-inside-a-step),
the parent reports the enclosing step’s name and phase. The child has its
own `stepCount` and `progress`. An existing void child’s `gate.wait` counts
as one step named after the child.

## Follow the latest step

Each value identifies one occurrence of a `Step` and its latest phase.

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
cleanup. The lifecycle changes immediately. Use `await boot.stop()`
to wait for all work to return.

`name` is the stable developer-authored diagnostic name supplied to `Step`.
Map it to localized copy before showing it to the user.

## Build a local list

Keep one list per cycle, keyed by step ID. Give the containing view the
cycle’s identity as shown in the [weighted bar](#show-a-progress-bar).

```swift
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
      if let index = steps.firstIndex(where: { $0.id == step.id }) {
        steps[index] = step
      } else {
        steps.append(step)
      }
    }
  }
}
```

A step ID is stable for a declaration within one startup, even with
duplicate names. Each cycle starts once, so `attempt` is always 1.
A replacement gets a new progress stream and fresh IDs.

## Understand subscription behavior

Each access to `progress` creates an independent subscription. A subscriber
joining after execution has begun first receives the latest phase of every step
already reached, in order of first publication, including skipped steps.
It then receives every later phase transition. Steps not yet reached do not
emit placeholder values.

Progress transitions are semantic events, so active subscriptions retain
unconsumed values in order. Cancel a subscription when its consumer disappears.
Cancelling iteration removes only that subscriber and does not cancel boot.
The stream ends once teardown joins all work, including background steps.
Later subscribers receive the final phases and then finish. On replacement,
subscribe to the new cycle and cancel the old UI subscription.

The stream is nonthrowing. A step failure appears as
`BootProgress.Phase.failed`, carrying a `Hajime.Failure`. A contained
failure leaves the overall state alone. For dependent work, await
`boot.ready()`. A failed attempt [throws its original error](errors.md).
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
`.failed` first when reporting both kinds of failure. Use `step.id` to
deduplicate reports if your observer resubscribes. For a snapshot of the
current cycle, read `boot.nonFatalFailures`. A replacement starts with an empty list.

## Count steps and identify final phases

`boot.stepCount` counts declared step occurrences, including duplicate names,
nested steps, background work and steps with `.when` conditions. A builder
`if` that excludes a step at construction leaves it out of the count.
The total stays fixed even if a failure prevents later steps from running.
For a live count of started steps, keep the distinct IDs of non-skipped
events in this cycle. A later subscriber may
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
can receive a terminal phase during replay. Use the step ID to avoid counting
the same outcome twice across subscriptions.

## Show a progress bar

Choose weights in the app when steps differ in cost. Here the database
accounts for 75 of 100 points. The app gives full credit for a skipped
milestone because no more work is needed for it. It gives no credit for
failure or cancellation. Background work has no weight in this example.

```swift
import Hajime
import SwiftUI

struct BootProgressBar: View {
  let boot: Hajime.Cycle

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
        for await step in boot.progress {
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

Use one view identity per startup so replacing the handle resets the bar.

```swift
if case .initializing = boot.state {
  BootProgressBar(boot: boot)
    .id(ObjectIdentifier(boot))
}
```

Use a unique name for each weighted milestone and declare it on every run.
The set makes replay safe and counts each name once. If several steps share
a name, the first success or skip would earn all its points. For a list of
individual occurrences, [key by step ID](#build-a-local-list).

Treat the bar as an estimate. Use [bootstrap state](bootstrap.md#observe-initialization)
to present success, failure or cancellation. Use `ready()` to decide
when dependent work can start.
