# Hajime

- Start with [llms.txt](llms.txt) for consumer choices and the version boundary. Check [Package.swift](Package.swift) and compile public examples with plain `import Hajime`.
- Keep one [builder](Sources/Hajime/Plan.swift). A caller owns every operation in a standalone plan. Only [Bootstrap](Sources/Hajime/Bootstrap.swift) owns work that can continue after readiness. Keep persistence, callback matching, access policy and navigation in the app.
- When changing execution, test cooperative teardown, rapid replacement, cancellation after readiness and a cancelled waiter alongside a surviving waiter. Check skipped declarations and both sides of a background budget. Use controlled synchronization in [tests](Tests/HajimeTests).
- For [Resumable](Sources/Hajime/Resumable.swift), check early and duplicate callbacks, multiple readers, initial failure, continuation-only recovery, explicit cancellation and direct self-waits. Keep initial work lazy and terminal results stable.
- Check observation and timing separately. Preserve progress identity across attempts and pair overlapping intervals even with duplicate names. Keep callback contents and error descriptions out of diagnostics.
- Run `swift test` and `swift test --configuration release`. For integration changes, exercise the [sample](SampleApp/README.md) with cold and warm links, repeated locks and reset.
- Update Swift comments, affected [guides](README.md#documentation), [migration notes](docs/migration.md), [llms.txt](llms.txt), sample and [changelog](CHANGELOG.md) when public contracts change. Keep the installation pin and release links aligned.
