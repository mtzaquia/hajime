# Trace execution

## Follow a lifecycle in Console

Enable optional debug logs before starting the root. The setting applies to the
whole process and can be read or changed from any actor.

```swift
@MainActor
func startApplication() -> Execution<Application> {
    Hajime.debug = .normal
    return Hajime.start(Application())
}
```

This example uses the [quick start's Application](../README.md#five-minute-start).
In Console, include debug messages and filter by subsystem `eu.lelfe.hajime`
and category `Hajime`.

| `Hajime.DebugLogLevel` | What appears in a debug build |
| --- | --- |
| `.off` | No optional logging. This is the default. |
| `.normal` | Lifecycle and step starts, skips, outcomes, elapsed times, requests, suspension, restoration, budget expiry and teardown |
| `.trace` | All normal logs plus parallel boundaries, replacement and event queuing and routing decisions |

Each line includes the first eight characters of the execution's `info.id`.
Match this ID to `measurement.execution.id` to distinguish overlapping sessions.
A replacement gets a new ID. If startup appears stuck, look for a request or
step that began without a matching completion.

```text
[startup][12345678] → started cycle="Session"
[request][12345678] → started request="Unlock" cycle="Session"
```

The switch is independent of instrumentation. `.disabled` silences signposts and
custom timing hooks. Optional logs compile out of release builds. Background
failure, event error, prolonged wait and teardown diagnostics remain active at
every level. Hajime omits business IDs, callback values, request contents and
error descriptions. Keep sensitive data out of cycle and step names.

## Name an execution

By default the display name is the definition's type name. Implement
`Cycle.name` to distinguish operations that use the same definition.

```swift
struct BankConnection: Resident, Swappable {
    let reconnect: Bool

    var name: String { reconnect ? "Bank.Reconnect" : "Bank.Connect" }
}
```

Hajime reads `name` once at registration. Logs, signposts, interval hooks and
measurements use that same `execution.info.name`. Choose from a small set of
public labels. Check existing `name: String` properties for sensitive values.

Both operations above occupy the same slot under one parent. Changing the
label leaves `app[BankConnection.self]` and `app.ready(BankConnection.self)`
unchanged. Use a [stable ID](ownership.md#choose-an-identity) for independent
connections that can each be replaced.

## Measure intervals

Instruments signposts are enabled by default. Pass `instrumentation:` to start
or spawn. The nearest override applies to its descendants. Use `.disabled` to
silence timing and `.automatic` to restore signposts.

Filter by definition type to follow every [Session](../README.md#five-minute-start)
across replacements. A different feature can also call its type `Session`
without matching this filter.

```swift
let tracing = Instrumentation.measurements { measurement in
    guard measurement.execution.is(Session.self) else { return }
    print(measurement.execution.id, measurement.scope, measurement.duration)
}
```

Both `interval.execution` and `measurement.execution` expose the same metadata.
Use `name` for display. Choose the filter that matches the question.

| Which work? | Filter on `execution` |
| --- | --- |
| Every execution of this exact definition type | `execution.is(Session.self)` |
| One particular session | `execution.id == session.info.id` |
| Direct children of that session | `execution.parentID == session.info.id` |

Count started step intervals for actual work. Skipped steps have no timing interval.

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
| request | Interaction through cleanup. Registered handlers use the request type name. `perform` uses `Callback` for SDK callbacks and `Operation` for async closures. Keys are omitted. |
| awaiting | Actual wait for an external answer |
| readinessBudget | Delay imposed by a positive background budget |
| teardown | Join and cleanup |

Intervals overlap. Avoid summing them as elapsed time. A released budget leaves
the step alive. See [timing tests](../Tests/HajimeConsumerTests/InstrumentationTests.swift).
