# Migrate to the lifecycle API

[Install 2.0.0-beta.9](../README.md#install), then choose your starting
point from [beta.8](#upgrade-from-beta8), [1.1](#upgrade-from-11) or
[an earlier beta](#upgrade-from-an-earlier-beta).

## Upgrade from beta.8

**Audit every repeated resident spawn.** The default changed from
`.independent` to `.reuse`. A second call under the same parent with the
same name keeps the original configuration and returns the live child. Use `.replace`
when signing in as another user. Give simultaneous residents different
names or parents. Explicit policy variables for residents now use
`Hajime.Resident.Policy`. Plans and ephemerals keep `Hajime.Policy`
and default to `.independent`.

Keep `session.ready()` for one lifetime. Replace loops that catch
`.replaced` and look up the current session with
[`try await app.ready(.resident("session"))`](bootstrap.md#wait-for-a-resident).
This call also waits for first creation. Set `timeout:` if creation is optional.

### Submit cycle-owned work synchronously

Replace `try await session.run(plan)` with `try await session.submit(plan).value`.
For an inline plan, bind `let update = session.submit("refresh") { refresh }`
and read `try await update.value` when the outcome matters. Remove any
`Task` used solely to submit work from a synchronous callback. The cycle
selects work immediately and [owns it until cleanup](ownership.md#submit-a-plan).
Standalone `try await plan.run()` is unchanged.

### Move setup into startup

If you created an empty resident and scheduled a separate task to give it
work, move the work into its [startup builder](bootstrap.md#use-the-starting-cycle).
Use `app.spawn(.resident("session")) { session in … }` to access the child
from a step. For SDKs, use the pending parameter in an ephemeral’s startup
to install its callback before presentation.

**Startup builders now take one argument.** Change `Hajime.start("app") { prepare }`
to `Hajime.start("app") { _ in prepare }`. The same applies to both kinds of
`spawn`, including named builder functions. Omit the whole builder if there
is no startup work. Calls such as `Hajime.start("app")` stay valid.

Move cleanup that belongs to the whole lifetime into
[`onStop: { outcome in … }`](ownership.md#clean-up-on-stop) on `start` or
`spawn`. Handle errors inside this async closure. Keep cancellation handlers
that interrupt active work in the step itself.

**Replace bare handles in builders.** Change `Plan { gate }` to
`Plan { gate.wait }` for a void callback. Use `gate.ready` only if
initialization alone is sufficient. Read a typed result with
`try await payment.value` inside a step.

To keep immediate registration, bind `let gate = app.spawn(…)` before
building the plan. To register only when reached,
[call `spawn` inside a step](bootstrap.md#spawn-a-child-inside-a-step).
Await `child.ready()` for initialization or `gate.value` for completion.
A bare `app.spawn(…)` expression in a plan now fails to compile.

### Check isolation and tracing

Synchronous event handlers stay on the main actor. The async closures
passed to `.finish` and `onStop` are sendable and preserve their declared
isolation. Add `@MainActor` to closures that use main-actor state, for
example `onStop: { @MainActor _ in sdk.clearIdentity() }`.

To [trace a subtree](diagnostics.md#trace-a-cycle), supply `instrumentation:`
on its `spawn`. Omitting the argument keeps inheritance. Timing callbacks
still run synchronously on the reporting task.

### Update event delivery

- Change `Hajime.Cycle<AppEvent>` to `Hajime.Cycle` and
  `Hajime.Cycle<AppEvent>.Pending<Receipt>` to `Hajime.Ephemeral<Receipt>`.
  The declaration passed to `spawn` is now `Hajime.Ephemeral<Receipt>.Kind`.
  Inferred `.ephemeral("payment", Receipt.self)` calls stay the same.
  Use `some Hajime.Pending<Receipt>` for helpers that only read the outcome.
- Remove `events: AppEvent.self` from `Hajime.start`. Replace each `onEvent:`
  closure with a typed registration. Keep your existing enum if it still fits.
- Qualify enum cases at send sites, for example `app.send(AppEvent.foreground)`.
  The receiver no longer supplies a contextual type.

```swift
let app = Hajime.start("app") { _ in
  prepareRouter
} events: {
  .on(AppEvent.self) { event in
    switch event {
    case .foreground: return .pass { refresh }
    default: return .pass
    }
  }
  .on(URL.self) { url in .handled { navigate(to: url) } }
}
```

A cycle with no matching handler no longer delays delivery. If a route needs
a session to be ready, register it on that session or await `session.ready`
in the route’s plan.

**Audit fallback handlers.** Beta.8 dropped a resident’s queued events
when startup failed, the resident stopped or another resident replaced it.
Those events now [continue along their original routes](events.md#when-a-resident-disappears).
Test a link arriving during sign-out. The root can receive it even if the
session handler never ran. Validate the account before navigating. Work
already claimed with `.handled` or `.finish` stays consumed.

If an SDK already supplies a callback for a specific request, you can drop
the event wrapper and its correlation ID. Capture the child and call
[`finish(with:)`](events.md#finish-a-specific-request) directly. For a void
wait, use `let gate = app.spawn(.ephemeral("unlock"))` and `gate.finish()`.
Replace checks for `.finishing` or a terminal phase with `!gate.isPending`
when deciding whether an answer is still needed.

## Upgrade from 1.1

Decide who owns each execution. For work that ends with its caller, replace
`Bootstrap.run()` with `try await plan.run()`. For shared startup, keep the
cycle returned by `Hajime.start` at the app boundary. It starts immediately.
Omit `events` for an app that needs no handlers.

| 1.1 | Lifecycle API |
| --- | --- |
| `BootPlan`, `BootStep` | `Plan`, `Step`. Keep `Parallel` for independent branches. |
| `Bootstrap { … }` then `boot.start()` | `let app = Hajime.start("app") { _ in … }` on the main actor |
| `try await boot.waitUntilReady()` | `try await app.ready()` or `app.ready` inside a plan |
| `step.nonBlocking()` | `Background { step }` during startup |
| `step.nonBlocking(after: budget)` | `Background(waitingUpTo: budget) { step }` |
| `BootSignal` and `.waiting(for:)` | Spawn a pending child, finish it directly or through an event and await its `value` |
| `boot.cancel()` | `await app.stop()` to revoke readiness and join the subtree |
| `BootInstrumentation`, `measurement.bootstrap` | `Instrumentation`, `measurement.name` |
| `Bootstrap.Failure` | `Hajime.Failure`. Read `failure.error` for the original error. |

For repeated startup, [replace a resident](bootstrap.md#start-wait-and-stop)
under a stable root. Install a [callback handler](events.md#complete-a-payment-once)
before opening the provider. Each pending child accepts one result. Create a
new child for the next request. A provider that can recover from a transient
failure can [wait for availability](events.md#keep-push-availability-across-sessions).

## Upgrade from an earlier beta

These mappings start from beta.7. For earlier changes to typed errors,
plan matching and names, see the
[beta.7 migration notes](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.7/docs/migration.md).

| Previous spelling | 2.0.0-beta.9 |
| --- | --- |
| `Bootstrap("app") { … }` then `start()` | `Hajime.start("app") { _ in … }` |
| `Bootstrap.ready` | `Hajime.start("preview")` |
| `boot.readiness` / `try await boot.waitUntilReady()` | `app.ready` / `try await app.ready()` |
| Restart one bootstrap | Replace a resident under a stable root, or stop and recreate the root |
| `Scope()` | `app.spawn(.resident("session"))` |
| `scope.run(plan, policy: .reuse)` | `session.submit(plan, policy: .reuse).value` |
| `scope.begin(Resumable<T>(…), policy: .replace)` | `session.spawn(.ephemeral("request", T.self), policy: .replace)` |
| `resume(returning:)`, `resume(throwing:)`, `resume(with:)` | `pending.finish(with: .success(value))`, `pending.finish(with: .failure(error))`, `pending.finish(with: result)` |
| `await owner.cancel()` | `await owner.stop()` |
| `Bootstrap.StepFailure` / `Bootstrap.State` | `Hajime.StepFailure` / `Hajime.State` |

Make the app boundary main-actor isolated. The same plan builder works for
startup, standalone plans and handler plans. Only startup accepts `Background`.
Move standalone callback bridges into services or start an ephemeral under
an owner. Startup now runs immediately. Delay spawning if presentation must
wait for user intent. Match app callbacks to a request before claiming them.
See [SSO and payments](scenarios.md).

## Update observation and cancellation

Each handle represents one lifetime. Replace `.booting(attempt:)` with
`.initializing`. Use the retained cycle's identity when changing progress
subscriptions. Each new handle has a fresh startup and independent step IDs.
Readers of a specific handle stay with that lifetime across replacement.
Keep first-launch presentation state in the app.

Catch application errors directly. Use [cancellation reasons](errors.md)
to distinguish a cancelled caller from replacement or sign-out.
Check the difference between cancelling a reader and stopping the owner.

## Validate the migration

Exercise cold and warm links, a callback during initialization, late or
duplicate returns and sign-out during a provider request. Verify that
unrelated URLs still navigate and that stale returns cannot navigate.
Test a failed push registration followed by success across session changes.
Run the [sample](../SampleApp/README.md) for repeated locks and recovery.
