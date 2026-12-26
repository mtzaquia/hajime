# Own callbacks for a session

Use a `Scope` when several [resumables](resumable.md) should end together,
or when starting a request should replace or reuse an earlier one. Keep the
scope on the session or feature that owns the requests. A bootstrap restart
leaves them alone.

> `Scope`, `resume(with:)` and `Resumable.State.isTerminal` are unreleased.
> For 2.0.0-beta.2, see the [migration notes](migration.md#replace-callback-signals).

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

Matching uses the **name and input type within one scope**. For example,
`Resumable<Int>("payment")` and `Resumable<Void>("payment")` are separate.
Two requests that need separate outcomes should run independently.

| Policy | What `begin` returns |
| --- | --- |
| `.independent` (default) | The supplied operation. It stays outside replacement and reuse even when names and input types match. |
| `.replace` | The supplied operation. A matching pending attempt is cancelled before `begin` returns. |
| `.reuse` | The matching pending operation, or the supplied one if there is no pending match. |

The last two policies share the same matches. A replacement waits for the
previous plan to return before running its own work. During that wait its
state is `.running` and it buffers an early callback. Rapid replacements
preserve this ordering even if an intermediate attempt never starts.
Start replacements from outside the retiring plan. If a step awaits its
own replacement, each attempt will be waiting for the other.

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
precondition(retry.state == .cancelled)
```

Pass a fresh instance before reading or resuming it. Beginning the same
instance again cannot restart it or transfer ownership. After success,
failure or cancellation, the next call can start a fresh attempt. Previous
readers keep their original result.

## End a session

- Cancelling a reader only ends its wait. Use `await operation.cancel()` to
  cancel one operation and keep the scope open.
- At sign-out, `await session.cancel()` closes the scope permanently, cancels
  pending members and waits for their plans, including replaced work. New
  candidates are cancelled immediately. Create a new scope for the next session.
- A member calling `await session.cancel()` from its own work requests
  cancellation and returns to avoid waiting on itself. Await the call again
  from outside the scope to join cleanup.

`operation.state.isTerminal` means the outcome is fixed. Cancelled work may
still be returning. Steps must cooperate with cancellation. The app dismisses
presented UI, stops external requests and invalidates persisted callbacks.
Releasing a scope requests cancellation without waiting. Avoid retaining the
scope from a long-lived member and explicitly await teardown before disposing
of shared resources.

The [sample](../SampleApp/README.md#route-an-account-link) keeps the unlock
event across boot attempts and cancels it on reset.
