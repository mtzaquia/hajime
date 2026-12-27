# Migrate to Hajime 2

Check `Package.resolved` before changing call sites. Pin
[2.0.0-beta.7](../README.md#install), then follow the path for your version.

| Starting version | What to review |
| --- | --- |
| [1.1](#upgrade-from-11) | Run ownership, builder helpers, background work and callback signals. |
| [Beta.1 through beta.4](#upgrade-from-an-earlier-beta) | Scope matching, cancellation and timing names. |
| [Beta.5 and beta.6](#replace-typed-execution-errors) | Remove typed execution errors and check which operations can now match. |

## Update cancellation handling

Review catches around `plan.run()`, `session.run(…)`, `operation.value`
and `boot.waitUntilReady()`. **`catch is CancellationError` can still
compile and miss cancellation.** Use `catch let reason as CancellationReason`
when the cause matters or `Hajime.isCancellation(error)` to recognize
both Swift and Hajime cancellation. Direct self-waits throw `Hajime.DependencyCycle`.

Test a cancelled reader next to a surviving one, replacement and sign-out.
Only a cancelled caller gets `.reader`. Forwarding it through another step
or callback ends that operation with `.explicit`. Verify that launch and
session restarts [deliver the original failure](errors.md#forward-the-original-failure)
to the app handler.

## Update diagnostics

- Rename `Bootstrap.Failure` to `Hajime.Failure` in type annotations.
  Keep `case .failed(let failure)` and read `failure.error` from snapshots.
- Rename `BootInstrumentation` to `Instrumentation`. Read `measurement.name`
  and `interval.name` in place of `.bootstrap`. The measurement scope
  `.bootstrap` still identifies initialization. Update log filters to use `name=`.
- [Timing hooks](diagnostics.md#start-and-stop-a-trace) can launch independent
  waiters. If cancellation interrupts parallel cleanup, the active group and
  run report cancellation. A step that already failed keeps its failure.

## Upgrade from 1.1

Start by deciding who owns each run. Apply the [cancellation](#update-cancellation-handling)
and [diagnostic](#update-diagnostics) changes above to existing handlers.

### Choose a run owner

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

### Migrate builder helpers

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

### Update declarations and observers

- Rename `BootStep` to `Step` and `BootPlan` to `Plan`. Change `Bootstrap(plan: plan)`
  to `Bootstrap { plan }`. For a function reference, change
  `BootStep("restore", operation: session.restore)` to `Step("restore", session.restore)`.
  Trailing closures still work. Store a standalone parallel group as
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

### Replace callback signals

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

## Upgrade from an earlier beta

Check [cancellation](#update-cancellation-handling) and [diagnostics](#update-diagnostics)
even if the original code still builds.

### Replace typed execution errors

For beta.5 and beta.6, remove `Failable` and failure type arguments. Use
`Plan`, `Step` and `Resumable<Input>`. Let the builder infer the context of
`Parallel`. Typed service functions and Swift `Result` callbacks still work.

| Beta.5 and beta.6 | Beta.7 |
| --- | --- |
| `do throws(ExecutionError<PaymentError>)` | `do` with ordinary Swift catches |
| `case .failed(.declined)` | `catch PaymentError.declined` |
| `case .cancelled(.reader)` | `catch CancellationReason.reader` |
| `case .dependencyCycle` | `catch is Hajime.DependencyCycle` |
| `handle(Hajime.unwrap(error))` on beta.6 | `handle(error)` after filtering cancellation |

### Check scope matching

**Failure types no longer separate operations.** Two plans named `"refresh"`
can now replace or reuse each other even if their services throw different
errors. Give unrelated work different names or use `.independent`.
[Resumables match separately](scope.md#choose-a-policy) by name and input type.

For an existing `Plan("refresh") { … }`, use
`try await session.run(refresh, policy: .reuse)`. An inline submission
with the same name matches that plan. Unnamed plans match their copies.
Use [`Scope(instrumentation:)`](diagnostics.md#trace-a-scope) to trace selected work.

Store the result of `session.begin(candidate, policy: .reuse)`. Swift now
warns if you ignore it. Always deliver the callback to the
[selected instance](scope.md#share-an-authorization-prompt).

## Earlier beta versions

| Version | First available |
| --- | --- |
| [Beta.6](https://github.com/mtzaquia/hajime/tree/v2.0.0-beta.6#readme) | `Hajime.unwrap(_:)` for existing application handlers. |
| [Beta.5](https://github.com/mtzaquia/hajime/tree/v2.0.0-beta.5#readme) | Named plans, direct plan submission, `Failable` and `ExecutionError`. |
| [Beta.4](https://github.com/mtzaquia/hajime/tree/v2.0.0-beta.4#readme) | Scoped plans and owner cancellation reasons. Submit work with `session.run("refresh", policy: .reuse) { refresh }`. |
| [Beta.3](https://github.com/mtzaquia/hajime/tree/v2.0.0-beta.3#readme) | `Scope` for resumables, `resume(with:)` and `state.isTerminal`. |
| [Beta.2](https://github.com/mtzaquia/hajime/tree/v2.0.0-beta.2#readme) | `BootProgress.isNonFatalFailure`, the teardown warning and expiration of inherited self-wait guards. |
| [Beta.1](https://github.com/mtzaquia/hajime/tree/v2.0.0-beta.1#readme) | `Plan`, `Background` and `Resumable`. The original revision `4ce325c` predates `stepCount` and `phase.isTerminal`. |
