# Observe execution and step progress

Read `execution.state` from the main actor or iterate `execution.stateUpdates`
for the current state and subsequent changes. A resident initializes then becomes
ready. An ephemeral runs and may enter `.awaiting` at a suspension boundary.
Normal async work and requests keep their current state.

Both expose `.stopping(Outcome)` before terminal publication. At that point
`outcome` is available and `isTerminal` is false. After cleanup, residents
can be failed or cancelled. Ephemerals can also finish successfully.

## Track work

Read a resident's `startupProgress` on the main actor to show progress in SwiftUI.
The observable array starts empty and holds the latest phase of each step in
the order it first reported. Parallel steps can be active together. Background
steps can still update after readiness. To follow replacements, read
`app[current: Session.self]?.startupProgress` in the view.

To receive each subsequent transition, subscribe to `execution.progress` on a resident
or ephemeral. Each subscription replays the latest phases in first-report
order, then emits live changes including background work.
Subscriptions are independent and nonthrowing. The stream ends after teardown.
A replacement gets its own stream and IDs. Use the step ID to disambiguate repeated names.

`stepCount` counts discovered declarations. The continuation adds to the total
before its steps report. Restoration emits skips for bypassed steps. Neither
groups, suspension, requests nor children count as steps. Unreached steps after
failure need never emit a phase.

A running or waiting step becomes `.continuing` once its group releases readiness.
Skips, success, failure and cancellation are terminal phases. A failed step carries
the original error in `failure.error`. Check `step.isNonFatalFailure` even on replay.
Cancellation is reported when the work returns. If cancellation arrives while
an asynchronous `.when` predicate is running, its step reports `.cancelled`
even when the predicate returns `false`.

## Recognize a request waiting for an answer

When an unlock prompt takes over from a launch spinner, the view can read
the current run's progress directly.

```swift
@MainActor
func isWaitingForAnswer<Run: Resident>(_ run: Execution<Run>) -> Bool {
    run.startupProgress.contains { step in
        if case .waiting = step.phase { return true }
        return false
    }
}
```

A step enters `.waiting` when [request setup](events.md#answer-and-clean-up)
succeeds with an answer outstanding. Missing handlers, early answers, setup
errors and withdrawal during setup skip this phase. To use it as a signal
that a prompt is visible, have the handler return once presentation finishes.

With concurrent requests, the step stays in `.waiting` while any prepared
request still needs an answer. Once the last answer is accepted, a synchronous
read of `startupProgress` and a new `progress` subscription both show `.running`
immediately, even in the same turn as `pending.finish()`. Existing subscribers
receive the transition once. Request cleanup and caller resumption remain
asynchronous.

A timeout or withdrawal also ends a wait. Both phases can repeat under the
same step ID. After a background budget expires, the step stays `.continuing`
until it ends.

Each `Parallel` branch reports independently. Other work can still be running
while one step waits. A late subscriber to `progress` sees the current phase,
including `.waiting`. Ephemeral steps report it too. The ephemeral itself enters
`.awaiting` only at an `Awaiting` declaration.

Keep checking `isReady` or `state` for startup success or failure. Waiting
for a request leaves the resident in `.initializing`, and the progress stream
stays open after readiness.

## Weight a progress bar

Choose stable, unique milestone names and weights in the application. This example
counts a skipped milestone as complete and ignores unweighted background work.

```swift
@MainActor
func percentComplete(_ session: Execution<Session>) -> Int {
    let weights = ["restore": 75, "routing": 25]
    let done = session.startupProgress.compactMap { step -> String? in
        switch step.phase {
        case .succeeded, .skipped: step.name
        default: nil
        }
    }
    return Set(done).compactMap { weights[$0] }.reduce(0, +)
}
```

This uses the [quick start's Session](../README.md#five-minute-start).
Each replacement starts with its own progress. Drive navigation from readiness.
A percentage is only an estimate.
