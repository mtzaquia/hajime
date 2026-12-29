# Trace execution

Instruments signposts are enabled by default. Pass `instrumentation:` to start
or spawn. The nearest override applies to its descendants. Use `.disabled` to
silence timing and `.automatic` to restore signposts.

```swift
let tracing = Instrumentation.measurements { measurement in
    print(measurement.execution.id, measurement.scope, measurement.duration)
}
```

Compare `measurement.execution.id` with `session.info.id` or use `parentID` to
identify direct children without comparing labels. Count started step intervals
for actual work. Skipped steps have no timing interval.

```swift
let live = Instrumentation.intervals { interval in
    guard case .step(let name, _) = interval.scope else { return nil }
    print("Began", name)
    return { measurement in print("Ended", name, measurement.outcome) }
}
```

Each begin callback can return its own completion, so duplicate names and concurrent
branches stay paired. Callbacks are synchronous, may overlap and have no actor guarantee.
Use a thread-safe recorder. Blocking delays execution. For a main-actor-only SDK,
start and stop its live trace inside the isolated operation or forward completed
measurements to its actor. Signposts expose developer labels. Do not include payloads
or user identifiers. Failures report only the concrete error type.

| Scope | Duration |
| --- | --- |
| startup | Resident registration through readiness or an early stop |
| execution | Ephemeral lifetime including cleanup |
| step | Operation after conditions pass |
| request | Interaction through cleanup |
| awaiting | Actual wait for an external answer |
| readinessBudget | Delay imposed by a positive background budget |
| teardown | Join and cleanup |

Intervals overlap. Avoid summing them as elapsed time. A released budget leaves
the step alive. See [timing tests](../Tests/HajimeConsumerTests/InstrumentationTests.swift).
