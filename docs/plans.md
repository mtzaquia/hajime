# Compose and run plans

A `Step` names one asynchronous operation. A `Plan` groups declarations into a
reusable sequence. The builder evaluates once at construction. Every `run()` executes the plan
again, with its own cancellation and timing.

Name a plan once for timing and [scope matching](scope.md#choose-a-policy).
Use a stable name without user data.

```swift
let synchronize = Plan("sync") {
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
cancel, waits for it to return and throws the original error. Cancelling the caller
also cancels its execution and throws `CancellationReason.reader`. This guarantee covers work awaited by the steps.
An unstructured `Task` that a step creates and leaves running belongs to the app.

When work should continue across callers, [run it in a scope](scope.md#run-a-plan).
`try await session.run(synchronize, policy: .reuse)`
lets multiple callers await the same pending execution. A fresh call after
completion starts a new execution.

## Compose work that can fail

Services can use typed throws and result callbacks. A `Step` can call them,
await a [resumable](resumable.md) or run a nested plan without converting
errors. Catch specific application errors at the calling site.

```swift
import Hajime

enum PaymentError: Error { case declined, expired }

func capture(_ receipt: Int) async throws(PaymentError) {
  guard receipt > 0 else { throw .expired }
}

let confirmation = Resumable<Int>("confirmation")
let reply: @Sendable (Result<Int, PaymentError>) -> Void = confirmation.resume(with:)
let checkout = Plan("checkout") {
  Step("capture") {
    let receipt = try await confirmation.value
    try await capture(receipt)
  }
}

reply(.success(42))
do {
  try await checkout.run()
} catch PaymentError.declined {
  print("Choose another payment method")
} catch PaymentError.expired {
  print("Request a new authorization")
}
```

Each run calls `capture` with the shared result. To capture once for all
readers, put that step in the resumable's [continuation](resumable.md#run-a-continuation-after-confirmation).
A `Resumable<Void>` can appear directly in the builder as a named wait.
For a reusable step, return `Step` from a helper. See
[execution errors](errors.md) for cancellation and direct self-waits.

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
