# Migrating from 1.1.0

Pin [2.0.0-beta.3](../README.md#install) and migrate each coordinator according
to who owns its work. Keep the [1.1 reference](https://github.com/mtzaquia/hajime/tree/v1.1.0#readme)
handy when maintaining a target that still uses the stable package.

## Update cancellation handling

These changes apply to the unreleased checkout. For beta.3, use its
[tagged guide](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.3/docs/migration.md).

- Replace a self-resuming `Resumable<Void>` used to run a plain plan with
  `try await session.run("refresh", policy: .reuse) { refresh }`. Choose
  `.replace` if a new request should cancel pending work. A scoped plan and
  a callback with the same name match separately.
- At `operation.value` and `scope.run`, catch `CancellationReason` when the
  shared operation ends and `CancellationError` when the caller leaves.
  [Handle replacement and sign-out](scope.md#identify-cancellation) before
  presenting failures. A cancelled reader can leave a live operation behind.
- Match `case .cancelled(let reason)` on `Resumable.State`, or use
  `case .cancelled` to ignore the reason. Replace equality checks against a
  bare `.cancelled` with a pattern or a specific cause such as `.cancelled(.replaced)`.
  Bootstrap readiness, step progress and timing keep their existing phases.
- Catch `Hajime.DependencyCycle` in place of `Resumable<Input>.DependencyCycle`.
  It also covers a scoped plan directly reusing itself.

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

`@PlanBuilder<Plan>` produces `PlanBuilder<Plan>`, so a mechanical attribute
rename on a function returning `Plan` fails to compile. Let `Plan { … }` or
`Bootstrap { … }` infer the appropriate context.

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
