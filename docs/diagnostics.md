# Diagnose slow work and failures

Use Instruments to see which steps delay readiness. To send timings to your
own telemetry service, forward completed measurements or start and stop a
trace as each operation runs.

Use `Instrumentation` on `Bootstrap` or pass it to `plan.run(instrumentation:)`.
Use [`Scope(instrumentation:)`](#trace-a-scope) for session work. Each interval
and its measurement share the enclosing execution’s `name` and `runID`.
For an individual step’s name, match `.step(let name, _)` on `scope`.

## Profile a release boot

Give each coordinator a stable name and profile the app with Instruments.

```swift
let boot = Bootstrap("app-launch") {
  Step("restore-session") {
    try await session.restore()
  }

  Background {
    push.availability
    Step("associate-device") { @MainActor in
      guard let token = push.token else { return }
      try await server.register(token)
    }
  }
}
```

No instrumentation declarations belong inside the plan. Hajime emits
`OSSignposter` intervals under subsystem `eu.lelfe.hajime` and category
`Performance` in both debug and release builds. Start an Instruments recording
before launch to capture the complete request-to-readiness interval.

In the [push availability example](resumable.md#start-a-request-on-first-use),
the bootstrap measures the `push-available` wait and the `associate-device`
request. The wait can span multiple registration attempts. The standalone
resumable traces its `register` step separately with automatic instrumentation
and its own run ID.

## Trace a scope

Set the timing configuration once on the [owner](scope.md). It applies to
inline submissions, existing plans and both phases of a scoped resumable.

```swift
import Hajime

let session = Scope(instrumentation: .measurements { measurement in
  guard measurement.scope == .plan else { return }
  print(measurement.name, measurement.runID, measurement.outcome)
})

let refresh = Plan("refresh") { Step("load") {} }
try await session.run(refresh)

let authorization = session.begin(Resumable<Void>("authorization") {
  Step("present") {}
} resume: { _ in
  Step("finish") {}
}, policy: .reuse)
authorization.resume()
try await authorization.value
await session.cancel()
```

This emits three plan measurements. The two authorization phases have
the same name and distinct run IDs. If the reply arrives after the initial
plan finishes, neither measurement includes the wait between phases.
A callback without either plan has no intervals of its own. Measure a step
awaiting that callback to include the wait.

Reusing a pending operation adds no trace. A replacement gets a fresh run
after its predecessor returns. Unused candidates, rejected work and
independently owned bootstraps do not inherit the handler. Standalone
resumables and scopes created with `Scope()` use `.automatic`.

## Forward completed intervals

Use `Instrumentation.measurements(_:)` when another observability system
needs a duration and outcome.

```swift
let boot = Bootstrap(
  "app-launch",
  instrumentation: .measurements { measurement in
    bootTelemetry.enqueue(measurement)
  }
) {
  appBootPlan
}
```

Hajime invokes the callback synchronously on whichever task completes an
interval. `bootTelemetry` must therefore be safe to call concurrently and
should enqueue or record in constant time. Do not perform network, disk, actor,
or other suspending work directly in the callback. Hajime does not create a
`Task` for each measurement.

The callback adds to the automatic Instruments signposts. Use
`instrumentation: .disabled` to disable signposts, callbacks, and debug timing
diagnostics for a coordinator.

## Start and stop a trace

Use `.intervals` when a tracer needs a live start hook. Return a completion
closure for each interval you track. This keeps simultaneous steps with
identical names paired correctly.

```swift
let instrumentation = Instrumentation.intervals { interval in
  guard case .step(let name, _) = interval.scope else { return nil }
  let trace = telemetry.startTrace(name: name)
  return { measurement in
    trace.stop(outcome: measurement.outcome)
  }
}
```

The example assumes a thread-safe, sendable trace handle. Each returned
closure receives its matching measurement exactly once when the work ends.
Both callbacks are synchronous and may run on different tasks. The bootstrap
records the request timestamp in `start()`. Its root and scheduling begin
callbacks and signposts run later on the scheduled task. Use the completed
measurement's `duration` to include time before a live tracer could start.

There is no main actor guarantee. Use a thread-safe adapter with an immutable
snapshot of any session metadata needed by a synchronous tracer. A `Sendable`
conformance alone gives no access to main actor state. If the tracer requires
the main actor, keep the trace inside an actor-isolated operation. Scheduling
separate tasks for start and stop can shift timestamps or reorder the calls.

Tasks started by a timing callback can wait for the observed work or join
its cancellation. They run independently of the [self-wait guard](bootstrap.md#start-independent-work-outside-a-step).
Return from the callback promptly so the measured work can continue.

Step conditions run before `.step` and `.operation` intervals begin. Slow
conditions can explain gaps between steps in a root trace. Skipped steps
emit [progress](progress.md) only. A zero-duration interval would count
a skip as executed work in timing summaries.

## Count started steps

For a `task_count` metric, decide whether the count covers declarations,
steps started by readiness, or all steps that eventually start. Only the
declared count is known upfront. To count starts, increment a thread-safe
counter once for each `.step` interval. Group by `runID` so a retiring run
cannot add to the next attempt's count.

```swift
let instrumentation = Instrumentation.intervals { interval in
  if case .step = interval.scope {
    telemetry.incrementTaskCount(for: interval.runID)
  }
  return nil
}
```

Count both occurrences of a repeated name. Ignore `.operation` to avoid
counting each step twice. If you sample the counter at the end of the
`.bootstrap` interval, a released group may still start more steps later.
For a final total, accumulate the increments per run in the telemetry
service. A failed or cancelled run may never reach some declarations.

## Interpret a measurement

Use `Instrumentation.Measurement` to relate work to a single execution.

| Field | Meaning |
| --- | --- |
| `name` | The enclosing bootstrap, plan or resumable name. Unnamed plans use `"plan"`. |
| `runID` | An opaque identifier shared by every interval from one execution. |
| `attempt` | The one-based start number for a coordinator. Independent plan runs each use 1. |
| `stepNames` | The declaration order for the full execution, including duplicates and skipped steps. |
| `scope` | The orchestration boundary that completed. |
| `startOffset` | Its start relative to the execution request. |
| `duration` | Time elapsed within that boundary. |
| `outcome` | Success, cancellation, readiness release, or failure with only a concrete error type. |

Start with the root interval and inspect its children. Overlapping durations do not add up to the root duration.

| Scope | Interval |
| --- | --- |
| `.bootstrap` | From the synchronous `start()` request through plan success, failure, or cancellation. |
| `.plan` | A standalone or scoped plan, or one phase of a resumable, through completion of its work. |
| `.scheduling` | From `start()` until plan execution can begin, including the previous attempt’s teardown. |
| `.step` | Execution after conditions pass, including callback waits inside the step. |
| `.operation` | Only the closure passed to `Step`. |
| `.parallel` | A group from child launch until every child finishes or releases readiness. |
| `.readinessBudget(steps:)` | Time spent waiting for a group with a positive budget, ending with `.releasedReadiness` if the budget expired. |
| `.background(steps:)` | The complete group, including time spent inside the budget. |

A background interval can finish after the bootstrap interval. Both have the
same `runID`. The scopes carry the names in that group. For the total declared
step count, use `interval.stepNames.count` on the root interval. This also
works at trace start. For a progress view, use
[`boot.stepCount` and final step phases](progress.md#count-steps-and-identify-final-phases).

Swift cancellation and `CancellationReason` both produce `.cancelled` timing
outcomes. Each interval reports its own outcome. For example, if one parallel
step fails and the owner cancels during sibling cleanup, the failed step keeps
`.failed(errorType:)`. The parallel group and enclosing run report `.cancelled`.

To instrument a standalone plan, use `try await plan.run(instrumentation: instrumentation)`.
Each invocation has its own `runID` and uses `plan.name` for the timing label.
Embedding a plan keeps the enclosing run's name and step list. Standalone
plans have no scheduling or background intervals.

## Inspect failures and waits

Enable logging once at the application composition root.

```swift
#if DEBUG
Hajime.debug = .normal
#endif
```

`Hajime.debug` is process-wide and safe to read or update from concurrent
tasks.

| Level | Events |
| --- | --- |
| `.off` | No optional lifecycle logs. Warnings remain enabled. This is the default. |
| `.normal` | Boot, step and readiness-release events, with timing for plans, scheduling, steps, budgets and background groups. |
| `.trace` | Adds parallel boundaries and operation timings. |

Use `.normal` for routine boot investigation. Use `.trace` when the shape or
overlap of the plan matters.

Group log entries by trace ID. If a step starts but never finishes, check the
dependency it awaits. For a [resumable](resumable.md#lifetime-and-cancellation),
`.idle` means the initial plan has yet to start. A [scoped replacement](scope.md)
can stay `.running` while the previous attempt finishes cleanup. In `.awaitingResume`,
check that the callback reaches the same instance. If a restart stalls in
scheduling, look for a previous operation that ignores cancellation.

Inspect `boot.state` for a failed attempt and `boot.nonFatalFailures` for
errors after [background release](bootstrap.md#follow-the-outcome). Those
errors produce warnings even in release builds with `.disabled` timing and
`.off` logging. Optional lifecycle logs compile out of release builds.

## Investigate a stalled teardown

Hajime logs a warning after five seconds of pending bootstrap teardown. It appears once per retiring attempt, including in release builds
with `.disabled` timing and `.off` logging.

```text
[boot] ⚠︎ teardown pending | boot="app-launch" attempt=2 elapsed=5.003s active=["sync"]
```

Look for an operation or step condition that ignores cancellation or a
callback bridge that never resumes. The active list identifies outstanding
step occurrences, including duplicate names. It can be empty during work
outside a step, such as a plan condition. The warning leaves the join in
place. The next attempt must wait until the old work releases its resources.

## Keep diagnostic data safe

Bootstrap, plan, step and resumable names are public metadata. Use stable labels
such as `"restore-session"`. Keep tokens, account IDs, URLs and request
parameters out of names. Hajime's measurements and signposts omit callback
values and use only the concrete error type. Apply your own redaction when
reporting the original error from state or progress.

Leave debug logs off when profiling. Console output and synchronous trace
handlers can change the timings you are measuring.
