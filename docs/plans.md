# Compose and run plans

A `Step` names one asynchronous operation. A `Plan` groups declarations into a
reusable sequence. The builder evaluates once at construction. Every `run()` executes the plan
again, with its own cancellation and timing.

```swift
let synchronize = Plan {
  Step("download") { try await service.download() }
  Parallel {
    Step("persist") { try await database.persist() }
    Step("index") { try await search.index() }
  }
}

try await synchronize.run()
```

The download finishes first. The next two operations can overlap. The caller
resumes once both have returned. If either fails, Hajime asks the other to
cancel, waits for it to return and throws the failure. Cancelling the caller
also cancels its execution. This guarantee covers work awaited by the steps.
An unstructured `Task` that a step creates and leaves running belongs to the app.

When work should continue across callers, [run it in a scope](scope.md#run-a-plan)
(unreleased). `try await session.run("sync", policy: .reuse) { synchronize }`
lets multiple callers await the same pending execution. A fresh call after
completion starts a new execution.

## Reuse a sequence

A nested plan stays sequential, even as a child of `Parallel`. The two
operations inside `synchronize` still depend on the download.

```swift
let refresh = Plan {
  Parallel {
    synchronize
    Step("refresh-settings") { try await settings.load() }
  }
  Step("render") { @MainActor in viewModel.render() }
}

let boot = Bootstrap {
  Step("restore-session") { try await session.restore() }
  refresh.when { await session.isSignedIn }
}
```

Use `Plan { Parallel { … } }` to store a reusable concurrent group. A single
`PlanBuilder` infers the context from `Plan` or `Bootstrap`. Only bootstrap
declarations accept [Background](bootstrap.md#give-work-a-readiness-budget), including in parallel
branches. A standalone plan always waits for its work to return.

## Check a condition each time

Builder `if`, `if let`, availability checks and `for` loops choose declarations
at construction. Use `.when` on a plan or step to check current state when
execution reaches it. The example above checks the session after restoration
on every start. Chained conditions run in order until the first false result.

When a bootstrap skips a plan, it reports `.skipped` for every nested step in declaration order.
Checks finish before `.running` and step timing begin. Put slow or fallible
prerequisites in a named step so they appear in progress and diagnostics.
The skipped plan runs no operations and emits no step timings. Skipping a
[resumable](resumable.md) declaration leaves its shared operation alone.

## Priorities and failure

`Step` defaults to `.userInitiated`. Request a different priority at the step.
Swift may raise its effective priority when another task waits for it.
Use `@MainActor` on the operation for UI work. A requested priority does
not select an executor. When several callers run the same plan concurrently,
they share the services its closures capture. Isolate mutable state in those
services or serialize runs in the caller.

```swift
Step("refresh-cache", priority: .utility) {
  do {
    try await cache.refresh()
  } catch is CacheUnavailable {
    try await cache.loadLocalCopy()
  }
}
```

Handle recoverable failures locally. This example still waits for the fallback.
If it succeeds, the step reports `.succeeded`. Record the recovery in the app
if you need to distinguish it from a successful refresh. Catch only errors
the app can recover from so cancellation and unexpected failures propagate.
Any unhandled failure stops the sequence. A [released background group](bootstrap.md#give-work-a-readiness-budget)
records failures separately. Keep cancellation cooperative, especially when
bridging a callback or doing long synchronous work.

See [Readiness](bootstrap.md), [Progress](progress.md) and
[Instrumentation](diagnostics.md).
