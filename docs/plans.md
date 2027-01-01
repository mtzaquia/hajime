# Declare work

Use `var steps: Startup` on a resident. A finite child declares `Steps<Void>`
or `Steps<Output>`. A [restorable child](scenarios.md) also specifies its event type.
The same builder checks all three shapes. Use the optional step closure
parameter for the typed execution.

## Choose how work runs

A `Step` gives an operation a name, progress and a place in the sequence.
Keep ordinary function calls inside it. Split them into steps when order,
conditions or separate timing matter. For work that needs its own lifetime,
[spawn a child](ownership.md).

| Requirement | Declaration |
| --- | --- |
| Load the profile before configuring its SDK | Two consecutive steps |
| Load independent preferences together and wait for both | `Parallel { … }` |
| Warm a cache without delaying startup | `Background { … }` |
| Give the cache a head start, then continue even if it is still running | `Background(waitingUpTo: .milliseconds(300)) { … }` |

`Parallel` starts sibling declarations concurrently. Directly nested `Parallel`
groups flatten into one group. A failed branch cancels all outstanding siblings
before the group waits for them to return.

Only residents can use `Background`. A positive budget delays the next
declaration until completion or expiry. Failure before expiry fails startup,
even if reporting or sibling cleanup crosses the deadline. Once released,
work continues under the resident. A later failure ends that group and appears
in [progress](progress.md) without revoking readiness.

Parallel branches inside one `Background` share a budget. Separate background
groups inside `Parallel` have independent budgets. Flattening stops at the
background boundary. Directly nesting background groups is unsupported.

To wait for an optional operation and continue after a recoverable failure,
catch that specific error inside a required step. Let cancellation and
unexpected errors propagate.

## Reuse steps

Use `@StepBuilder` on a computed property or function to extract declarations.
Put the helper on a single definition, or extend `Cycle` to share it across
residents and ephemerals. A helper can mix plain steps with steps that take
the current execution.

```swift
struct ProfileSDK: Sendable {
    let loadProfile: @Sendable () async throws -> Void
    let configure: @Sendable () async throws -> Void
}

extension Cycle {
    @StepBuilder
    func attachUser(to sdk: ProfileSDK) -> Steps<Void> {
        Step("load-profile") { try await sdk.loadProfile() }
        Step("configure-sdk") { try await sdk.configure() }
    }
}

struct SignedInSession: Resident {
    let sdk: ProfileSDK

    var steps: Startup {
        attachUser(to: sdk)
        Parallel { preferences }
    }

    @StepBuilder
    private var preferences: Steps<Void> {
        Step("language") { print("Loading language") }
        Step("appearance") { print("Loading appearance") }
    }
}

struct RefreshProfile: Ephemeral {
    let sdk: ProfileSDK
    var steps: Steps<Void> { attachUser(to: sdk) }
}
```

**Read the helper as if its declarations were written inline.** Both owners
load the profile before configuring the SDK. The resident then loads language
and appearance concurrently. Moving `attachUser(to:)` into `Parallel` would
also run its two steps concurrently, so keep dependent steps outside that group.

Each occurrence gets a fresh progress ID. Operations that run are measured under
the enclosing execution. The helper adds no step or lifetime. If its builder
reads main-actor state, mark the helper `@MainActor`.

Use `Steps<Void>` for work followed by another declaration. A helper returning
`Steps<Output>` can supply the final value of an ephemeral or its continuation.
Keep `Background` in resident startup and `Awaiting` in the ephemeral's own
`steps`. Both can contain calls to helpers.

Resident steps can end with `await owner.spawn(...)` and discard the handle.
In a helper shared across cycle types, write `_ = await owner.spawn(...)` to
discard it explicitly. An ephemeral can return the handle, but its children
stop when it ends. Spawn longer-lived children under a resident.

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
`.when` keeps the step in the count and emits `.skipped` unless the step
was [cancelled during evaluation](progress.md#track-work). Only `Void` steps
can be skipped.

## Choose a final step from a callback

The last declaration in `Steps<Output, Event>` is `Awaiting`. Its first closure
matches events on the main actor from registration. The second builds the
remaining steps once preparation succeeds and an answer is available. An
`if` inside `then` reads state at that time.

For example, a payment provider can authorize a payment for later capture or
capture it immediately. Once the app has [verified the return](scenarios.md#handle-early-and-duplicate-callbacks),
it sends the provider's status to that checkout with `checkout.send(status)`.

```swift
struct Receipt: Sendable { let id: String }
enum PaymentReturn: Sendable {
    case authorized
    case captured(receiptID: String)
}

struct Checkout: Ephemeral {
    let id: String
    let fetchReceipt: @Sendable (String) async throws -> Receipt
    let capture: @Sendable (String) async throws -> Receipt

    var steps: Steps<Receipt, PaymentReturn> {
        Awaiting { .handled($0) } then: { reply in complete(reply) }
    }

    @StepBuilder
    private func complete(_ reply: PaymentReturn) -> Steps<Receipt> {
        if case .captured(let receiptID) = reply {
            Step("fetch-receipt") { try await fetchReceipt(receiptID) }
        } else {
            Step("capture") { try await capture(id) }
        }
    }
}
```

Both branches produce the `Receipt` the caller awaits through `checkout.value`.
Only the selected step appears in progress. Use a single step with the decision
inside its closure if you want both paths to share one progress entry.

An event and its answer can have different types. In the [bank example](scenarios.md#link-an-account)
a URL produces an authorization. Swift infers the answer when the first return
is `.handled(value)`. If a guard returns `.passed` first, specify the matcher's
return type, for example `Awaiting { url -> EventMatch<Authorization> in … }`.
When sending through a shared root, correlate the callback to its transaction
before returning `.handled`. A matcher that accepts every event of its type is
best reserved for a dedicated event or a targeted send.

## Infer the result in a custom protocol

For a generic `F: Ephemeral`, the result of `try await work.value` is
`F.Body.Output`. The `Steps<Receipt, PaymentReturn>` declaration above already
supplies `Receipt` as the output and `PaymentReturn` as the event.

If an app protocol groups flows that share a callback type and each flow
provides its own `steps`, you can default its `Value` to `Body.Output`.

```swift
protocol PaymentFlow: Ephemeral where Body == Steps<Value, PaymentReturn> {
    associatedtype Value: Sendable = Body.Output
}

extension Checkout: PaymentFlow {}
```

Generic code can now use `F.Value` for any `F: PaymentFlow`. For `Checkout`,
Swift infers `Value` as `Receipt` even though a helper builds the final step.

### Share default steps

When the protocol supplies a default implementation of `steps`, the associated
type default alone can fail to infer `Value` for custom bodies. Redeclare
`steps` in the protocol so Swift sees `Value` directly in its return type.

```swift
protocol OutsideWait: Ephemeral where Body == Steps<Value, Result<Value, any Error>> {
    associatedtype Value: Sendable
    @MainActor var steps: Steps<Value, Result<Value, any Error>> { get }
}

extension OutsideWait {
    @MainActor @Builder<Self, Body> var steps: Body {
        Awaiting { .handled($0) } then: { result in Step("receive") { try result.get() } }
    }
}

struct ConsentWait: OutsideWait {
    typealias Value = Bool
}

struct CodeWait: OutsideWait {
    var steps: Steps<String, Result<String, any Error>> {
        Awaiting { .handled($0) } then: { result in Step("normalize") { try result.get().uppercased() } }
    }
}
```

This pattern assumes a shared result or an independently owned wait. For
a single SDK callback already tied to its caller, use [ordinary Swift](events.md#decide-where-a-callback-belongs).
If multiple waits can accept the same `Result` type, send to the intended
execution directly or correlate the event before accepting it.

`ConsentWait` supplies only its result type and uses the shared body.
`CodeWait` supplies its own body, so Swift infers `String`. The explicit
`@Builder<Self, Body>` on the extension allows its final `Awaiting`.
