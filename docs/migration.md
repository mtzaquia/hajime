# Migrate to Hajime 2

This guide covers [2.0.0-beta.5](../README.md#install). If you are coming from
1.1, [choose a run owner](#choose-a-run-owner) and review how your
app [handles execution errors](#update-cancellation-handling). For apps
pinned to beta.4, use the [previous migration guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.4/docs/migration.md).

## Submit an existing plan

Beta.5 adds `Plan("refresh") { … }` and
`try await session.run(refresh, policy: .reuse)`. Move the name from the
scope call to the declaration when submitting an existing plan. The
[inline builder](scope.md#run-a-plan) remains available. Give each plan a
stable name if independently constructed declarations should match.

`Plan.name`, `Bootstrap.name` and `Resumable.name` expose the public timing
labels. The defaults are `"plan"` and `"application"` for plans and bootstraps.
Resumables always require a name.

## Update cancellation handling

Audit every catch around `plan.run()`, `scope.run`, `operation.value` and
`boot.waitUntilReady()`, including `catch { handle(error) }`. That code still
compiles and passes an `ExecutionError` to the handler. A handler that checks
for an update requirement or a network failure can show a generic message
instead. Check both first launch and restarts after sign-in or sign-out.

| Previously | Beta.5 |
| --- | --- |
| The underlying application error | `.failed(let underlying)` |
| `CancellationError` when a caller leaves | `.cancelled(.reader)` |
| `CancellationReason` thrown directly by shared work | `.cancelled(.explicit)`, `.cancelled(.replaced)` or `.cancelled(.scopeEnded)` |
| `Hajime.DependencyCycle`, `Bootstrap.ReadinessCycle` or the previous resumable cycle error | `.dependencyCycle` |

`CancellationReason` is now the payload of `.cancelled`. A step or callback
that reports Swift's `CancellationError` produces `.cancelled(.explicit)`.
A cancelled readiness waiter leaves the bootstrap running. Cancelling the
bootstrap itself delivers `.cancelled(.explicit)` to its waiters.
See [how to distinguish causes](scope.md#identify-cancellation).

### Forward the original failure

**Unreleased, after beta.5.** If your handler accepts `any Error`, use
`Hajime.unwrap(_:)` to remove one outer `.failed` wrapper. It leaves Swift
errors, cancellation reasons and dependency cycles unchanged.

```swift
do {
  try await boot.waitUntilReady()
} catch {
  guard !Hajime.isCancellation(error) else { return }
  handle(Hajime.unwrap(error))
}
```

**On beta.5**, extract the failure with a switch. This also lets you handle
dependency cycles separately.
Inside a closure such as `Task { … }`, Swift can infer `error` as `any Error`
even with one throwing call. Give the `do` block an explicit throws type to
switch exhaustively. Pass only the payload of `.failed` to the app's handler.

```swift
Task {
  do throws(ExecutionError<any Error>) {
    try await boot.waitUntilReady()
  } catch {
    switch error {
    case .failed(let underlying): handle(underlying)
    case .cancelled: return
    case .dependencyCycle: assertionFailure("Initialization waited for itself")
    }
  }
}
```

Use `do throws(ExecutionError<MyError>)` for a `Failable<MyError>` plan or
resumable. A `catch is CancellationError` can still compile and miss Hajime
cancellation. Match `.cancelled` or use `Hajime.isCancellation(error)` when
the type has been erased.

### Update step annotations

Ordinary declarations accept heterogeneous errors. To [declare one domain
failure](plans.md#declare-a-failure-type), use `Failable<MyError>`. Change
`func restore() -> Step` to `func restore() -> Step<any Error>` for a helper
that accepts different errors. Use `Step<Never>` or `Step<MyError>` when known.
Pass a function reference without the old `operation:` label. Trailing closures
are unchanged. Let the builder infer the context and failure arguments of
`Parallel` and `PlanBuilder`.

## Upgrade from 1.1

Keep the [1.1 reference](https://github.com/mtzaquia/hajime/tree/v1.1.0#readme)
handy when maintaining a target that still uses the stable package.

## Choose a run owner

In 1.1, cancelling the task that called `boot.run()` also cancelled the
bootstrap. In 2.0, cancelling a readiness waiter only stops that wait.
If the work should disappear with the caller, run a `Plan` directly.

```swift
let refresh = Plan {
  Step("refresh") { try await accounts.refresh() }
}
try await refresh.run()
```

For shared initialization, put `start()` at the application boundary.
Multiple consumers can wait without triggering another attempt.

```swift
let boot = Bootstrap { refresh }
boot.start()

// In a consumer
try await boot.waitUntilReady()
```

## Migrate builder helpers

For a helper that returned `BootPlan` with `@BootPlanBuilder`, remove the
builder attribute and return a `Plan` directly.

```swift
func prepare() -> Plan {
  Plan {
    Step("restore") { try await session.restore() }
    Step("routing") { try await router.prepare() }
  }
}

let boot = Bootstrap { prepare() }
```

A builder attribute produces builder components. Return the constructed
plan from the helper and let `Plan { … }` or `Bootstrap { … }` infer the context.

## Update declarations and observers

- Rename `BootStep` to `Step` and `BootPlan` to `Plan`. Change `Bootstrap(plan: plan)`
  to `Bootstrap { plan }`. Store a standalone parallel group as
  `Plan { Parallel { … } }` so Swift can infer its context.
- Use [`.when`](plans.md#check-a-condition-each-time) for per-run checks.
  Builder control flow still chooses declarations once.
- Move `step.nonBlocking()` to `Background { step }` in the bootstrap.
  Replace `step.nonBlocking(after: duration)` with
  `Background(waitingUpTo: duration) { step }`. Keep independent budgets
  in separate groups, including inside `Parallel`.
- Replace equality checks against `.booting` with `if case .booting = boot.state`
  or compare to `.booting(attempt: 1)` for the first request. Handle `.skipped`
  in progress switches. In [timing](diagnostics.md#interpret-a-measurement)
  switches, add `.plan`, replace `.nonBlocking(step:)` with `.background(steps:)`
  and change `.readinessBudget(step:)` to `.readinessBudget(steps:)`.
  Both group scopes carry an array of names. The background interval includes
  the time inside the budget.
- Use `await boot.cancel()` before disposing resources. This closes readiness
  even after success. A synchronous caller can start a `Task` to await teardown.
- `start()` still schedules immediately. Its plan now waits for all prior work,
  including released steps. Remove any dependency on the next run to unblock
  an old step. Ensure long-running operations respond to cancellation.
- A step reports cancellation when it returns. Use the bootstrap's state to
  reflect a cancellation request immediately.
- Non-fatal failures emit release warnings. Check that step names contain
  only safe diagnostic text.
- Keep the `.failed(let failure)` pattern. Use
  [`step.isNonFatalFailure`](progress.md#report-non-fatal-failures) to distinguish
  contained failures, including on replay. If cancellation stalls, check the
  [teardown warning](diagnostics.md#investigate-a-stalled-teardown).

See [Readiness](bootstrap.md) for the full lifecycle.

## Replace callback signals

`BootSignal`, `BootSignalError`, `BootStep.waiting(for:)` and the grouped handler
overloads have been removed. See [Resumable operations](resumable.md).

| Previous use | Replacement |
| --- | --- |
| `BootSignal<T>("name")` | `Resumable<T>("name")` |
| `signal.succeed(value)` or `signal.fail(error)` | `operation.resume(returning: value)` or `operation.resume(throwing: error)` |
| `signal.succeed()` | `operation.resume()` for `Void` |
| `signal.resolve(result)` | `operation.resume(with: result)` |
| `try await signal.wait()` | `try await operation.value` |
| `step.waiting(for: event)` | Await the event in the step or declare a separate `Resumable<Void>` step. |
| `.signalWait` and `.signalHandler` timing scopes | Measure the named waiting step or give distinct operations their own steps. |

Check `operation.state.isTerminal` for a permanent outcome. A cancelled
operation may still be cleaning up. To replace a session registry, retain
a [`Scope`](scope.md) and pass fresh operations to `session.begin(_:policy:)`.
This starts initial work without a reader. Use the returned instance,
especially for `.reuse`. Keep standalone operations for lazy startup.

A standalone resumable belongs to its creator. Every terminal outcome is cached for the
instance’s lifetime, including errors. Replace per-run rearming with a new
instance at the service boundary. To share an outcome across starts, keep
the same instance. A restart never resets a resumable.

When migrating a `.waiting(for:then:)` handler, decide how often it should run.
Put work needed once per callback in the continuation. Keep per-attempt work
in the reading step. For [push registration](resumable.md#start-a-request-on-first-use),
share a `Resumable<Void>` for token availability. Leave it pending across
recoverable failures and store the latest token in the app before resuming.
Each session reads that token when its association step runs.

Use `Parallel` for independent waits that should propagate the first failure
and cancel other readers. For typed values used together, Swift’s `async let`
can start both reads concurrently. Awaiting a tuple observes errors in
argument order, so use a throwing task group if either failure must end the
wait while another callback is still pending.
