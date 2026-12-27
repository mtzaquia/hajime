# Own work for a session or feature

A `Scope` owns work that should survive individual callers and end together.
Keep the scope on the object that owns that lifetime. Use `run` for a plan
and `begin` for a [resumable](resumable.md) that needs an external callback.
A bootstrap restart leaves both alone.

> Named plans and [typed execution errors](plans.md#declare-a-failure-type)
> require beta.5 or later. When upgrading, [update cancellation handling](migration.md#update-cancellation-handling).

## Run a plan

Suppose launch must restore the session before deciding whether to sign in.
Put that decision in the launch plan. The bootstrap can then initialize
services for the selected account. A foreground refresh can share the same
owner or use a shorter session lifetime.

```swift
import Hajime

actor Account {
  private var signedIn = false

  func restore() { signedIn = false }  // Simulate an empty saved session.
  func needsSignIn() -> Bool { !signedIn }
  func signIn() { signedIn = true }
  func refresh() { print("Refreshing account") }
}

let account = Account()
let app = Scope()
let boot = Bootstrap {
  Step("configure") { print("Configuring services") }
}

try await app.run("launch", policy: .reuse) {
  Step("restore") { await account.restore() }
  Step("sign-in") { await account.signIn() }
    .when { await account.needsSignIn() }
  Step("initialize") {
    boot.start()
    try await boot.waitUntilReady()
  }
}

let session = Scope()
let refresh = Plan("foreground") {
  boot.readiness
  Step("refresh") { await account.refresh() }
}
try await session.run(refresh, policy: .replace)

await session.cancel()
await boot.cancel()
await app.cancel()
```

`app.run("launch", policy: .reuse) { … }` builds its declarations on the
caller’s actor each time. `session.run(refresh, policy: .replace)` takes an
existing plan and uses its name. Both wait for the selected execution.
Keep side effects inside steps because `.reuse` can select an existing run.

Cancelling one caller ends only its wait, even
if it was the last caller. For work that should stop with its caller, use
[`plan.run()`](plans.md).

The app decides what ends at sign-out. Here the app scope can outlive
several sessions. Each session gets a new scope. Starting a bootstrap inside
a step leaves that bootstrap responsible for its own teardown.

## Replace a pending payment

A synchronous handler can begin a payment without creating a task to cancel
the previous attempt. Give the payment service the callback for that specific
attempt. This example simulates two requests and a late reply.

```swift
import Hajime

enum PaymentError: Error { case declined }
typealias Reply = @Sendable (Result<Int, PaymentError>) -> Void

let session = Scope()
let first = session.begin(Resumable<Int>("payment"), policy: .replace)
let firstReply: Reply = first.resume(with:)

let next = session.begin(Resumable<Int>("payment"), policy: .replace)
let nextReply: Reply = next.resume(with:)

firstReply(.success(1))  // Ignored. The first attempt was cancelled.
nextReply(.success(2))
let receipt = try await next.value
print(receipt)           // 2

await session.cancel()
```

`begin` accepts all four [resumable shapes](resumable.md). It schedules any
initial plan immediately, even without a reader. Put work that must wait for
previous cleanup inside that plan. A service call you make yourself after
`begin` returns can overlap cleanup.

For a URL callback, the app still validates the request ID and routes it to
the right attempt. Never forward a late response to whichever operation is
current. Keep names stable and free of user data.

## Choose a policy

Matching stays inside one scope and requires the **same failure type**.
Choose stable names without personal data.

- `Plan("refresh") { … }` matches other plans named `"refresh"`, including
  inline work submitted with `scope.run("refresh", policy: .reuse) { … }`.
- `Plan { … }` matches only copies of that declaration, including copies made
  with `.when`. The timing label `"plan"` never groups unrelated unnamed plans.
- `Failable<PaymentError>.Plan("refresh")` matches only plans declaring
  `PaymentError`. The inline builder always uses `any Error`.
- Resumables also require the same name and input type. A plan called `"payment"`,
  `Resumable<Int>("payment")` and `Resumable<Void>("payment")` have separate lifetimes.

| Policy | What happens when work is submitted |
| --- | --- |
| `.independent` (default) | Start a separate operation. It stays outside matching. |
| `.replace` | Cancel a match immediately. Start the new work when its predecessor returns. |
| `.reuse` | Share a pending match. Otherwise start fresh after any previous cleanup. |

`.replace` and `.reuse` see the same matches. A chain of rapid replacements
preserves the ordering even when a queued attempt never starts. A resumable
waiting for its predecessor is `.running` and buffers an early callback.
A plan trying to reuse itself throws `.dependencyCycle`. Keep indirect
dependencies acyclic and submit replacements from outside the retiring work.

## Share an authorization prompt

Always use the returned instance with `.reuse`. The unused candidate stays
unbound. Keep side effects inside `Step` so constructing another candidate
doesn't present the prompt twice.

```swift
import Hajime

func authorize(in session: Scope) -> Resumable<Void> {
  session.begin(Resumable<Void>("authorize") {
    Step("present") { print("Present authorization") }
  }, policy: .reuse)
}

let session = Scope()
let prompt = authorize(in: session)
let anotherReader = authorize(in: session)
precondition(prompt === anotherReader)
prompt.resume()
try await anotherReader.value

let retry = authorize(in: session)
precondition(retry !== prompt)
await session.cancel()
precondition(retry.state == .cancelled(.scopeEnded))
```

Pass a fresh instance before reading or resuming it. Beginning the same
instance again cannot restart it or transfer ownership. After success,
failure or cancellation, the next call can start a fresh attempt. Previous
readers keep their original result.

## Identify cancellation

Both `try await scope.run(…)` and `try await operation.value` distinguish a
caller leaving from shared work ending. The error delivered to the reader
identifies which happened, even if another cancellation follows.

| Execution error | What ended |
| --- | --- |
| `.cancelled(.reader)` | This caller stopped waiting. Other callers can continue. |
| `.cancelled(.explicit)` | Someone cancelled the operation, or its work or callback reported Swift cancellation. |
| `.cancelled(.replaced)` | A newer matching attempt took over. |
| `.cancelled(.scopeEnded)` | The owner closed or rejected work submitted after closure. |

```swift
import Hajime

func readPayment(_ payment: Resumable<Int>) async throws(ExecutionError<any Error>) {
  do {
    print(try await payment.value)
  } catch {
    switch error {
    case .cancelled(.replaced): return  // The new attempt owns the presentation.
    case .cancelled(.reader): return    // The request can still be pending.
    default: throw error
    }
  }
}
```

Use `error.isCancellation` to handle all reasons alike. After Swift erases
the type, `Hajime.isCancellation(error)` recognizes Swift's `CancellationError`
and any specialization of `ExecutionError.cancelled`.

In the example, other errors propagate to the caller. A cancelled resumable stores the same
reason in `.cancelled(let reason)` for observation and future reads. The
first terminal outcome wins. Cancellation can reach readers while a step is
still unwinding. Await the owner’s cancellation to join cleanup.

## End a session

- Cancelling a reader only ends its wait. Use `await operation.cancel()` to
  cancel one operation and keep the scope open.
- At sign-out, `await session.cancel()` closes the scope permanently, cancels
  pending members and waits for their plans, including replaced work. New
  candidates are cancelled immediately. Create a new scope for the next session.
- A member calling `await session.cancel()` from its own work requests
  cancellation and returns to avoid waiting on itself. Await the call again
  from outside the scope to join cleanup.

Steps must cooperate with cancellation. The app dismisses
presented UI, stops external requests and invalidates persisted callbacks.
Releasing a scope requests cancellation without waiting. Avoid retaining the
scope from a long-lived member and explicitly await teardown before disposing
of shared resources.

The [sample](../SampleApp/README.md#route-an-account-link) ends its navigation
scope on restart, keeps the session’s unlock event, and ends both scopes on reset.
