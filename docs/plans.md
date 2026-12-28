# Compose and run plans

A `Step` names one asynchronous operation. A `Plan` groups declarations into a
reusable sequence. The builder evaluates once at construction. Every `run()` executes the plan
again, with its own cancellation and timing.

Name a plan once for timing and [policy matching](ownership.md#choose-a-policy).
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

When work should continue across callers, [submit it to a cycle](ownership.md#submit-a-plan).
`try await session.submit(synchronize, policy: .reuse).value`
lets multiple callers await the same pending execution. A fresh call after
completion starts a new execution.

## Compose work that can fail

Services can use typed throws and result callbacks. A `Step` can call them,
await a [pending child](events.md) or run a nested plan without converting
errors. Catch specific application errors at the calling site.

```swift
import Hajime

enum PaymentError: Error { case declined, expired }

func capture(_ receipt: Int) async throws(PaymentError) {
  guard receipt > 0 else { throw .expired }
}

let app = Hajime.start("app")
let payment = app.spawn(.ephemeral("payment"), events: {
  .on(Int.self) { receipt in .finish { try await capture(receipt) } }
})
app.send(42)
try await payment.value
```

Capture runs once across readers. Use `payment.wait` in a plan to await
this void child. Call a step independently
with `try await step()`. It executes as a one-step plan and honors `.when`.
For a reusable step, return `Step` from a helper. See
[execution errors](errors.md) for cancellation and direct self-waits.

## Spawn from a plan

Call [`cycle.spawn(…)` inside a step](bootstrap.md#spawn-a-child-inside-a-step)
in standalone plans, event responses or startup. The plan owns the wait.
The cycle receiving the call owns the child. Cancelling a plan or a parallel branch
ends its wait and leaves the child with that cycle. Stopping the owner
also cancels and joins its children.

For a value-producing request, create the handle in a step and read its
result there. Specify the output type so Swift catches an accidental
discard. In a void context Swift can infer a single-expression closure
as returning `Void` and warn about an unused result.

```swift
let checkout = Plan {
  Step("pay") { @MainActor in
    let payment = session.spawn(.ephemeral("payment", Int.self)) { pending in
      Step("request") { @MainActor in
        requestPayment { result in pending.finish(with: result) }
      }
    }
    let receipt = try await payment.value
    try await capture(receipt)
  }
}
```

For an existing void callback, `gate.wait` reads that same result on
every run, including a callback received before the first run.
To apply the matching policy on each run, call `spawn` inside the
operation. A local binding in the builder itself runs at construction,
even if a later `.when` check skips the plan.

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

let boot = Hajime.start("app") { _ in
  Step("restore-session") { try await session.restore() }
  refresh.when { await session.isSignedIn }
}
```

Use `Plan { Parallel { … } }` to store a reusable concurrent group. A single
`PlanBuilder` infers the context from `Plan` or cycle startup. Only startup
declarations accept [Background](bootstrap.md#give-work-a-readiness-budget), including in parallel
branches. A standalone plan always waits for its work to return.

## Check a condition each time

Builder `if`, `if let`, availability checks and `for` loops choose declarations
at construction. Use `.when` on a plan or step to check current state when
execution reaches it. The example above checks the session after restoration
on every start. Chained conditions run in order until the first false result.

When a cycle skips a plan, it reports `.skipped` for every nested step in declaration order.
Checks finish before `.running` and step timing begin. Put slow or fallible
prerequisites in a named step so they appear in progress and diagnostics.
The skipped plan runs no operations and emits no step timings. Skipping a
[`gate.wait`](events.md) step leaves its shared operation alone.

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
