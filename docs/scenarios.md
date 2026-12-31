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

Forward every incoming URL once with `app.send(url)`, including the launch URL.
The app restores its outstanding link before root readiness. The link has one
matcher for both cold and warm returns.

```swift
import Foundation

struct OpenBank: Request {
    let transaction: Int
}

struct Authorization: Sendable {
    let code: String
}

struct LinkAccount: Ephemeral {
    let id: Int
    let parse: @Sendable (URL, Int) -> Authorization?
    let claimAndComplete: @Sendable (Int, Authorization) async throws -> String

    var steps: Steps<String, URL> {
        Step("open") { link in
            try await link.request(OpenBank(transaction: id))
        }

        Awaiting { url in
            if let authorization = parse(url, id) {
                return .handled(authorization)
            }
            return .pass
        } then: { authorization in
            Step("complete") { try await claimAndComplete(id, authorization) }
        }
    }
}

struct BankingSession: Resident {
    let pendingLink: @Sendable () async throws -> LinkAccount?

    var steps: Startup {
        Step("restore-link") { session in
            if let link = try await pendingLink() {
                await session.spawn(link, from: .awaiting)
            }
        }
    }
}

struct BankingApp: Resident {
    let session: BankingSession

    var steps: Startup {
        Step("session") { app in
            let banking = await app.spawn(session)
            try await banking.ready()
        }
    }
}

@MainActor
func receive(_ url: URL, in app: Execution<BankingApp>) {
    app.send(url)
}
```

For a new link, persist the pending transaction and call `banking.spawn(link)`.
Register a [request handler](events.md#request-an-answer) for `OpenBank` on
the session or root. Finish that request when the provider opens.

On relaunch, load the outstanding transaction for the authenticated user.
`spawn(link, from: .awaiting)` skips opening the provider and registers the
matcher even if no URL has arrived. It always starts a fresh execution.
Restore once during startup. When a URL arrives, call `app.send(url)` directly.
Restoring on every callback would replace a live link and discard its answer.

A session can own one active `LinkAccount`. If storage holds multiple records,
the application must decide which transaction to restore. Looping over them
under the same parent would repeatedly replace the link.

**Wait for the session's readiness during root startup.** Registration of a
child alone does not delay its parent. Waiting for the link's `value` here
could block the queued callback that completes it. The [executable example](../Tests/HajimeConsumerTests/AppScenarios.swift)
also checks access before completing the operation.

## Handle early and duplicate callbacks

- Match the URL synchronously by scheme, destination and transaction. Return
  `.pass` for unrelated events and `.handled(answer)` for a match. Keep the
  matcher free of side effects. It can run again for a duplicate.
- The first match reserves the answer immediately, even during preparation.
  Use [one entry point](events.md#handle-a-cold-return) to preserve send order
  across restoration. Earlier steps must succeed before `then` runs. Matching duplicates are consumed
  until stopping begins. Use `try await work.value` for the final result.
- Once the execution stops, it no longer intercepts events. The app must
  validate user binding, expiry and cancellation, and atomically claim the
  transaction in durable storage before applying effects. Handle stale provider
  URLs at the root so they cannot trigger ordinary navigation.
- When the app starts an SDK separately, [guard against a late start](ownership.md#prevent-a-late-sdk-start).
  Process termination does not guarantee cleanup.

## Observe answer acceptance

On `main`, an execution with `Steps<Output, Event>` exposes the observable
`hasAcceptedAnswer` property. A gate can hide its prompt immediately while
the continuation still runs. This API is unreleased.

```swift
struct UnlockPrompt: Ephemeral {
    var steps: Steps<Void, Void> {
        Awaiting { .handled($0) } then: { _ in Step("dismiss") {} }
    }
}

@MainActor
func shouldShowPrompt(_ gate: Execution<UnlockPrompt>) -> Bool {
    gate.outcome == nil && !gate.hasAcceptedAnswer
}
```

The property starts false on a fresh or restored execution. It changes once,
when the matcher accepts an answer. A pass or an unanswered stop leaves it
false. Acceptance survives preparation failure, replacement and teardown.
Every replacement starts with `hasAcceptedAnswer == false`, including a
restoration. An earlier handle retains its own history.

Read this as the history of the execution. A queued event can match later,
and an earlier event can win while a later `send` is being routed. To tell
whether a particular request reply won, use `pending.finish(with:)` on its
[responder](events.md#request-an-answer). To wait for a split operation to
finish, await `work.value`.

## Other integrations

- **SSO during startup.** Register a login ephemeral before opening the provider.
  Send the URL to the root. The login matcher can intercept during startup. This lets
  it finish even when ordinary app delivery is waiting for initialization.
- **Payments.** Match the transaction ID to reject late callbacks from a replaced payment.
  [Choose a final step](plans.md#choose-a-final-step-from-a-callback) from the verified payment status.
  See [duplicate, early and cold returns](../Tests/HajimeConsumerTests/RestorationTests.swift).
- **Push registration.** Keep token availability in a long-lived provider. A transient
  registration failure leaves availability pending. Answer on success and cache the latest
  token for the next session. Register a fresh waiter per request if callers overlap.
- **Profile and SDK.** Load the profile before requesting the token and attaching the user.
  Clear SDK identity during session cleanup. See the [push and restart example](../Tests/HajimeConsumerTests/AppScenarios.swift).
