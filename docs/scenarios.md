# Integrate native services and restore callbacks

A shared Swift module owns the session and decides when an account can be
linked. The native app presents the lock, opens the bank and forwards URLs.
Here is what happens when the user returns with the app locked.

1. The native app sends the URL to the root. The live or restored `LinkAccount`
   accepts its own callback.
2. The link requests `RequireAccess`. The shared root waits for `Access` to
   become ready. Other services can keep running.
3. The user unlocks. The native handler finishes the pending `Unlock` request.
   The access resident becomes ready and the link can complete.

The [consumer tests](../Tests/HajimeConsumerTests/AppScenarios.swift) exercise
cold and warm returns with simulated services.

## Inject native handlers

In the shared Swift module, expose the requests that native code can handle.
Keep the access policy private. The root accepts a collection of handlers
through its initializer and adds its own with `platform.handle`.

```swift
import Foundation
import Hajime

public struct Unlock: Request {}
public struct OpenBank: Request {
    public let url: URL
}

private struct RequireAccess: Request {}

public struct BankingApp: Resident {
    private let session: BankingSession
    private let platform: Requests

    public init(session: BankingSession, platform: Requests) {
        self.session = session
        self.platform = platform
    }

    public var requests: Requests {
        platform.handle(RequireAccess.self) { app, pending in
            _ = try await app[ready: Access.self]
            pending.finish()
        }
    }

    public var steps: Startup {
        Step("start") { @MainActor app in
            app.spawn(Access())
            let banking = app.spawn(session)
            try await banking.ready()
        }
    }
}

private struct Access: Resident {
    var steps: Startup {
        Step("unlock") { access in try await access.request(Unlock()) }
    }
}
```

The native app receives a configured `BankingSession` from the shared module.
It builds `BankingApp.Requests` and passes it to the root. Here the window
shows a lock while `prompt` is present and calls `didUnlock()` after successful
authentication. The app retains the returned execution and forwards each
incoming URL with `app.send(url)`.

```swift
import Foundation
import Hajime
import Observation
import SharedBanking

@MainActor @Observable
final class BankWindow {
    private(set) var prompt: PendingRequest<Unlock>?

    func start(
        session: BankingSession,
        open: @escaping @MainActor @Sendable (URL) async throws -> Void
    ) -> Execution<BankingApp> {
        let platform: BankingApp.Requests = .handle(Unlock.self) { @MainActor pending in
            self.prompt = pending
            pending.onStop { @MainActor _ in self.prompt = nil }
        }
        .handle(OpenBank.self) { @MainActor pending in
            try await open(pending.input.url)
            pending.finish()
        }

        return Hajime.start(BankingApp(session: session, platform: platform))
    }

    func didUnlock() {
        prompt?.finish()
    }
}
```

**Both sets of handlers belong to the same root.** Native code cannot name
the private `RequireAccess`. Registering a type twice on one owner fails a
precondition. A child can supply a [nearer handler](events.md#request-an-answer)
for its subtree. Test each host's registrations because a missing handler
fails when requested. This window assumes one unlock prompt at a time.

## Launch and relock

The root waits for session restoration. It can become ready while the app
is locked. To relock, spawn a new `Access()` under the root from the shared
module. A pending `try await app[ready: Access.self]` waits through relocks and failed
unlock attempts. The app spawns a new `Access` to retry.
[Choose the access resident as owner](bootstrap.md#decide-what-should-wait-for-unlock)
for work that must also stop on relock.

## Link an account

In the shared module, restore the outstanding link before session readiness.
A fresh link asks the host to open the provider. That request finishes when
the browser opens. The authorization arrives later as an event.

```swift
public struct BankingSession: Resident {
    let pendingLink: @Sendable () async throws -> LinkAccount?

    public var steps: Startup {
        Step("restore-link") { session in
            if let link = try await pendingLink() {
                await session.spawn(link, from: .awaiting)
            }
        }
    }
}

struct LinkAccount: Ephemeral {
    let url: URL
    let match: @Sendable (URL) -> String?
    let claimAndComplete: @Sendable (String) async throws -> String

    var steps: Steps<String, URL> {
        Step("open") { link in
            try await link.request(OpenBank(url: url))
        }

        Awaiting { callback in
            if let code = match(callback) { return .handled(code) }
            return .passed
        } then: { code in
            Step("access") { link in try await link.request(RequireAccess()) }
            Step("complete") { try await claimAndComplete(code) }
        }
    }
}
```

For a new link, persist the pending transaction and call `banking.spawn(link)`.
For a cold return, load only the outstanding transaction for the authenticated
user. Restore once with `from: .awaiting`. This skips opening the browser and
installs the matcher even if the URL has yet to arrive.

**Use `app.send(url)` on both paths.** Restoring on every callback would
replace the live wait and discard its answer. If storage holds multiple
records, choose which transaction to restore. A loop under the same parent
would repeatedly replace the link.

Wait for the session's readiness during root startup. Waiting for the link's
`value` there could block the queued callback that completes it.

## Handle early and duplicate callbacks

- Match the URL synchronously by scheme, destination and transaction. Return
  `.passed` for unrelated events and `.handled(answer)` for a match. Keep the
  matcher free of side effects. It can run again for a duplicate.
- The first match reserves the answer immediately, even during preparation.
  Use [one entry point](events.md#handle-a-cold-return) to preserve send order
  across restoration. Earlier steps must succeed before `then` runs.
  Matching duplicates are consumed until stopping begins.
- Once the execution stops, it no longer intercepts events. The app must
  validate user binding, expiry and cancellation, and atomically claim the
  transaction in durable storage before applying effects. Handle stale provider
  URLs at the root so they cannot trigger ordinary navigation.
- When the app starts an SDK separately, [guard against a late start](ownership.md#prevent-a-late-sdk-start).
  Process termination does not guarantee cleanup.

## Observe answer acceptance

An execution with `Steps<Output, Event>` exposes the observable
`hasAcceptedAnswer` property. The window can stop showing
“Waiting for bank” as soon as the callback matches, even if the user
still needs to unlock before linking completes. Read `current:` at each
level in the shared module so the window can observe the active link
without knowing its internal type.

```swift
@MainActor
public func isWaitingForBank(in app: Execution<BankingApp>) -> Bool {
    guard let link = app[current: BankingSession.self]?[current: LinkAccount.self] else { return false }
    return !link.hasAcceptedAnswer
}
```

`hasAcceptedAnswer` records this execution's history. It starts false, changes
once on acceptance and stays true through failure or teardown. A replacement
or restoration has its own history. A queued event can win during a later
`send`, so the flag cannot identify which send matched.

For the final result, await `link.value`. For a [request](events.md#answer-and-clean-up),
`pending.finish(with:)` tells the provider whether it reserved the answer.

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
