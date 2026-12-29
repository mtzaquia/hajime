# Declare work

Use `var steps: Startup` on a resident. A finite child declares `Steps<Void>`
or `Steps<Output>`. A [restorable child](scenarios.md) also specifies its answer type.
The same builder checks all three shapes. Use the optional step closure
parameter for the typed execution.

## Choose when to evaluate a condition

Hajime reads `steps` on the main actor when it registers an execution. Use a
builder `if` to choose which work to declare then. Use `.when` to read state
when execution reaches a step. Operations and conditions keep their own
isolation, so mark closures that need main-actor state with `@MainActor`.

```swift
@MainActor final class SessionStore {
    var preferencesEnabled = true
    var isSignedIn = false
}

struct Services: Resident {
    let session: SessionStore
    let restoreSignIn: @Sendable () async throws -> Bool

    var steps: Startup {
        Step("restore-session") { @MainActor in
            session.isSignedIn = try await restoreSignIn()
        }
        Parallel {
            if session.preferencesEnabled {
                Step("preferences") { print("Loading preferences") }
            }
            Step("profile") { print("Loading profile") }
                .when { @MainActor in session.isSignedIn }
        }
        Background(waitingUpTo: .milliseconds(300)) {
            Step("cache", priority: .utility) { try await Task.sleep(for: .seconds(1)) }
        }
        Step("route") { print("Navigation available") }
    }
}
```

The builder reads `preferencesEnabled` before `restore-session` runs, even though
the `if` appears below it. The profile step reads `isSignedIn` inside `.when`
after restoration finishes. Capturing a Boolean before startup would freeze
the earlier value.

A false builder `if` omits the step from `stepCount` and progress. A false
`.when` keeps the step in the count and emits `.skipped`. Only `Void` steps
can be skipped.

## Choose a final step from a callback

Hajime builds the body of `Awaiting` on the main actor when execution reaches
that point with an accepted answer. An `if` inside it reads state at that time.

For example, a payment provider can authorize a payment for later capture or
capture it immediately. Once the app has [verified the return](scenarios.md#handle-early-and-duplicate-callbacks),
it resumes the checkout with the provider's status.

```swift
struct Receipt: Sendable { let id: String }
enum PaymentReturn: Sendable {
    case authorized
    case captured(receiptID: String)
}

struct Checkout: Ephemeral, Swappable {
    let id: String
    let fetchReceipt: @Sendable (String) async throws -> Receipt
    let capture: @Sendable (String) async throws -> Receipt

    var steps: Steps<Receipt, PaymentReturn> {
        Awaiting { reply in
            if case .captured(let receiptID) = reply {
                Step("fetch-receipt") { try await fetchReceipt(receiptID) }
            } else {
                Step("capture") { try await capture(id) }
            }
        }
    }
}
```

Both branches produce the `Receipt` the caller awaits through `checkout.value`.
Only the selected step appears in progress. Use a single step with the decision
inside its closure if you want both paths to share one progress entry.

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
