# Migrate to the lifecycle API

Check `Package.resolved`, then [update the package pin](../README.md#install).
Start with [1.1](#upgrade-from-11) or [a previous beta](#upgrade-from-an-earlier-beta).
Both paths change how you [observe and cancel work](#update-observation-and-cancellation).

## Upgrade from 1.1

Decide who owns each execution. For work that ends with its caller, replace
`Bootstrap.run()` with `try await plan.run()`. For shared startup, keep the
cycle returned by `Hajime.start` at the app boundary. It starts immediately.
Use `Never.self` for an app that needs no events.

| 1.1 | Lifecycle API |
| --- | --- |
| `BootPlan`, `BootStep` | `Plan`, `Step`. Keep `Parallel` for independent branches. |
| `Bootstrap { … }` then `boot.start()` | `let app = Hajime.start("app", events: AppEvent.self) { … }` on the main actor |
| `try await boot.waitUntilReady()` | `try await app.ready()` or `app.ready` inside a plan |
| `step.nonBlocking()` | `Background { step }` during startup |
| `step.nonBlocking(after: budget)` | `Background(waitingUpTo: budget) { step }` |
| `BootSignal` and `.waiting(for:)` | Spawn a pending child, send the callback to the root and await the child's `value` |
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

| Previous spelling | This checkout |
| --- | --- |
| `Bootstrap("app") { … }` then `start()` | `Hajime.start("app", events: AppEvent.self) { … }` |
| `Bootstrap.ready` | `Hajime.start("preview", events: Never.self)` |
| `boot.readiness` / `try await boot.waitUntilReady()` | `app.ready` / `try await app.ready()` |
| Restart one bootstrap | Replace a resident under a stable root, or stop and recreate the root |
| `Scope()` | `app.spawn(.resident("session"))` |
| `scope.run(plan, policy: .reuse)` | `session.run(plan, policy: .reuse)` |
| `scope.begin(Resumable<T>(…), policy: .replace)` | `session.spawn(.ephemeral("request", T.self), policy: .replace) { … } onEvent: { … }` |
| `resume(returning:)`, `resume(throwing:)`, `resume(with:)` | Deliver a typed app event and return `.finish { try result.get() }` for a matching result |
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
A pending reader stays with its original lifetime across replacement.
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
