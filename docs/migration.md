# Migrate from beta.10

This branch changes the public API. Keep the [published guide](https://github.com/mtzaquia/hajime/tree/v2.0.0-beta.10)
for apps pinned to beta.10. Its [migration history](https://github.com/mtzaquia/hajime/blob/v2.0.0-beta.10/docs/migration.md)
covers earlier betas and 1.1.

| Previous | Current |
| --- | --- |
| `Hajime.start("app") { … }` | `Hajime.start(Application())` with a resident definition |
| `Hajime.Cycle` | `Execution<Application>` or the relevant definition |
| `Plan.run`, `submit`, `Submission` | Spawn an ephemeral and await its value |
| Reusable step arrays or plan fragments | Extract a [`@StepBuilder` helper](plans.md#reuse-steps) returning `Steps<Void>` or `Steps<Output>` |
| Named descriptors, explicit policies | Independent by default, opt into `Swappable` |
| Reuse on spawn | Read `app[Session.self]` or await `app.ready(Session.self)` |
| Callback completion on ephemeral | `Awaiting` with `resume(with:)`, or a request with `finish` |
| Event plan | Plain async work inside `.handled` or `.pass` |
| Single state enum | Resident and ephemeral states with shared `Outcome` |
| `BootProgress`, attempt, failure snapshot | `StepProgress`, execution ID and replayed failure classification |
| `Hajime.isCancellation`, `.scopeEnded` | `CancellationReason.isCancellation`, `.parentStopped` |
| `Hajime.debug` | Keep `.off`, `.normal` or `.trace` for [debug logging](diagnostics.md) |
| Plan and group timings | [Execution instrumentation](diagnostics.md#measure-intervals) |

If you tried the unreleased lifecycle API, replace explicit `Hajime<Session>`
annotations with `Execution<Session>`. Keep `Hajime.start(...)` and inferred
`spawn` calls unchanged. Hajime now reads `steps` and builds `Awaiting`
continuations on the main actor. If a helper reads `steps` through the `Cycle`
protocol, mark the helper `@MainActor` or use `await` from another actor.

Directly nested `Parallel` groups now share one cancellation boundary. A failure
in an inner branch can cancel outer siblings while another inner branch is
still cleaning up. `Background` keeps its own sequence and readiness budget.
If you used a raw `Block` to share declarations across builder contexts,
move the shared steps into a `@StepBuilder` helper. A startup block can no
longer introduce a nested `Background` through `Parallel`.

Update each owner before moving its children. Keep the root alive. A new spawn
always means a new execution. Readiness and outputs throw original failures.
Cancellation now passes through a stopping phase until cleanup returns.
On cold entry the ordinary event snapshot waits for the receiving resident's startup.
Review handlers that previously depended on an immediate snapshot.
