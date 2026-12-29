# Integrate native services and restore callbacks

The [executable banking example](../Tests/HajimeConsumerTests/AppScenarios.swift)
runs with simulated services. Its in-memory claim models the app's storage contract.

## Launch and relock

The root installs a banking resident and an access resident during startup.
The access resident requests authentication. Ordinary navigation and bank linking
request access from the root, which waits for the current access resident.
A new access execution locks the window again. Never make the unlock prompt itself
depend on access readiness.

## Link an account

The definition below delegates opening the bank app to the host. The bank returns
an authorization in a separate event. Only the final continuation needs that answer.

```swift
struct OpenBank: Request {
    let transaction: Int
}

struct Authorization: Sendable {
    let code: String
}

struct LinkAccount: Ephemeral, Swappable {
    let id: Int
    let complete: @Sendable (Int, Authorization) async throws -> String

    var steps: Steps<String, Authorization> {
        Step("open") { link in
            try await link.request(OpenBank(transaction: id))
        }

        Awaiting { authorization in
            Step("complete") { try await complete(id, authorization) }
        }
    }
}

@MainActor
func acceptClaimedReturn(
    session: Execution<Session>, link: LinkAccount, authorization: Authorization
) async throws -> String? {
    guard let work = session.resume(link, with: authorization) else { return nil }
    return try await work.value
}
```

For a new transaction, register an `.handle(OpenBank.self)` provider and call
`session.spawn(link)`. On return, call `acceptClaimedReturn` only after claiming
the matching transaction. Its `session` uses the [quick start](../README.md#five-minute-start)
definition. The executable example also gates access before completion.

1. Save a transaction tied to the authenticated user. Start an ephemeral keyed by its ID.
2. Ask the host to open the external URL. The host finishes that request when opening succeeds.
3. Suspend at the single `Awaiting` declaration. The provider can still observe scene changes
   through `.on` and pass them to analytics.
4. Forward the return URL to the root. The session validates the return and claims the
   transaction. Check scheme, destination, user binding, correlation, expiry and cancellation.
5. Call `session.resume(link, with: authorization)`. A matching live execution keeps its
   original definition. A missing execution starts directly at the continuation with
   the supplied dependencies.
6. Ask for access inside the continuation before updating the account. Both paths execute
   the same steps. The continuation gets a typed answer, with no persisted Swift task.

## Handle early and duplicate callbacks

**Each execution accepts at most one answer.** If the callback has the execution
handle, call `work.resume(with: authorization)` directly on every matching return.
Hajime makes the check and acceptance atomic, even when callbacks race. You can
discard the result or use it to run a side effect only for the accepted answer.

```swift
@MainActor
func receiveAuthorization(_ authorization: Authorization, for work: Execution<LinkAccount>) {
    guard work.resume(with: authorization) else { return }
    print("Authorization accepted")
}
```

You need no separate flag or `.awaiting` check to reject duplicate callbacks.
An answer can arrive while the bank app is still opening. Hajime buffers it
until execution reaches `Awaiting`. Earlier steps can still fail. Use
`try await work.value` to observe completion.

If the app starts an SDK outside the execution, it must also
[prevent a late start after cancellation](ownership.md#prevent-a-late-sdk-start).
Accepting an answer alone leaves that work under the app's control.

| State of the matching execution | `work.resume(with:)` | `session.resume(_:with:)` |
| --- | --- | --- |
| Preparing or waiting, no answer yet | `true` | Existing execution |
| Answer already accepted, including during completion | `false` | `nil` |
| Stopping | `false` | `nil` |
| Removed after teardown, no replacement | `false` on the old handle | Restored execution if the parent is open |

**Use parent-side resumption only after validating and claiming the transaction.**
It looks up the current swappable child by type and ID. A closed parent returns
`nil`. An open parent can restore a missing child, so retrying a rejected direct
callback through the parent could start the work again. Persist claims and
invalidate cancelled attempts to prevent replay across executions. A process
kill does not guarantee cleanup.

## Other integrations

- **SSO during startup.** Register a login ephemeral before opening the provider.
  Intercept its return inside that ephemeral and resume the exact handle. This lets
  it finish even when ordinary app delivery is waiting for initialization.
- **Payments.** Use the transaction ID for independent concurrent payments.
  [Choose a final step](plans.md#choose-a-final-step-from-a-callback) from the verified payment status.
  See [duplicate, early and cold returns](../Tests/HajimeConsumerTests/RestorationTests.swift).
- **Push registration.** Keep token availability in a long-lived provider. A transient
  registration failure leaves availability pending. Answer on success and cache the latest
  token for the next session. Register a fresh waiter per request if callers overlap.
- **Profile and SDK.** Load the profile before requesting the token and attaching the user.
  Clear SDK identity during session cleanup. See the [push and restart example](../Tests/HajimeConsumerTests/AppScenarios.swift).
