# Declare work

Use `var steps: Startup` on a resident. A finite child declares `Steps<Void>`
or `Steps<Output>`. A [restorable child](scenarios.md) also specifies its answer type.
The same builder checks all three shapes.

```swift
struct Services: Resident {
    let signedIn: Bool

    var steps: Startup {
        Parallel {
            Step("preferences") { print("Loading preferences") }
            Step("profile") { print("Loading profile") }.when { signedIn }
        }
        Background(waitingUpTo: .milliseconds(300)) {
            Step("cache", priority: .utility) { try await Task.sleep(for: .seconds(1)) }
        }
        Step("route") { print("Navigation available") }
    }
}
```

Steps run in order. Use the optional closure parameter for the typed execution.
A builder `if` omits a declaration entirely. A step's `.when` runs when reached,
short-circuits on false and emits a skip. Only void steps can be skipped.
The final step supplies an ephemeral's value. Handle conditional results explicitly,
for example with a step returning an optional.

## Release readiness

`Parallel` starts sibling declarations concurrently. A failed branch cancels
outstanding siblings and joins them. `Background` starts an owned sequence during
resident startup. With no positive budget, startup immediately continues. A positive
budget delays the next declaration until completion or expiry. Expiry leaves the
original operation running. An earlier failure stays fatal even if reporting
or sibling cleanup crosses the deadline. A later failure stops its group,
appears in [progress](progress.md) and leaves readiness intact.

Put independent sequences in separate background groups. Use parallel branches
inside one background group to share a budget. Use separate background groups
inside a parallel block for independent budgets. Directly nesting background
groups is unsupported. Only residents can declare them.
