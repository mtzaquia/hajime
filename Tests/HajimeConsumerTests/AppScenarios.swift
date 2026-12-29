import Foundation
import Hajime
import Testing

// Stand-ins for host services. In production the claim lives in durable storage.
private struct OpenURL: Request { let url: URL }
private struct RequireAccess: Request {}
private struct Unlock: Request {}
private struct SceneChange {}
private struct Authorization { let transaction: Int }

@MainActor private final class Host {
    var pending: PendingRequest<Unlock>?
    var opened: [URL] = []
    var linked: [Int] = []
    var navigation: [URL] = []
    var scenes: [String] = []
    var saved: Set<Int> = []

    func claim(_ url: URL) -> Authorization? {
        guard let id = Int(url.lastPathComponent), saved.remove(id) != nil else { return nil }
        return Authorization(transaction: id)
    }
}

private struct App: Resident {
    let host: Host
    var steps: Startup {
        Step("restore") { @MainActor app in
            app.spawn(Banking(host: host))
            app.spawn(Access())
        }
    }
    var requests: Requests {
        .handle(Unlock.self) { @MainActor request in
            host.pending = request
            request.onStop { @MainActor _ in host.pending = nil }
        }
        .handle(RequireAccess.self) { app, request in
            try await app.ready(Access.self)
            request.finish()
        }
        .handle(OpenURL.self) { @MainActor request in
            host.opened.append(request.input.url)
            request.finish()
        }
    }
    var events: Events {
        .on(SceneChange.self) { _ in
            host.scenes.append("analytics")
            return .pass
        }
        .on(URL.self) { url in
            guard url.host == "account" else { return .handled }
            return .handled { @MainActor app in
                try await app.request(RequireAccess())
                host.navigation.append(url)
            }
        }
    }
}

private struct Access: Resident, Swappable {
    var steps: Startup {
        Step("unlock") { access in try await access.request(Unlock()) }
    }
}

private struct Banking: Resident, Swappable {
    let host: Host
    var events: Events {
        .on(URL.self) { url in
            guard url.host == "bank" else { return .pass }
            return .handled { @MainActor session in
                guard let answer = host.claim(url) else { return }
                session.resume(Link(id: answer.transaction, host: host), with: answer)
            }
        }
    }
}

private struct Link: Ephemeral, Swappable {
    let id: Int
    let host: Host
    var steps: Steps<Int, Authorization> {
        Step("save") { @MainActor in _ = host.saved.insert(id) }
        Step("open") { link in
            try await link.request(OpenURL(url: URL(string: "https://bank.example/link/\(id)")!))
        }
        Awaiting { answer in
            Step("access") { link in try await link.request(RequireAccess()) }
            Step("complete") { @MainActor in
                host.linked.append(answer.transaction)
                return answer.transaction
            }
        }
    }
    var events: Events {
        .on(SceneChange.self) { _ in
            host.scenes.append("provider")
            return .pass
        }
    }
    @MainActor func onStop(_ outcome: Outcome) async { host.saved.remove(id) }
}

@Test @MainActor func bankReturnsAndOrdinaryLinksWaitForAccess() async throws {
    let host = Host()
    host.saved.insert(1)
    let app = Hajime.start(App(host: host))
    let account = URL(string: "demo://account")!
    let callback = URL(string: "demo://bank/1")!
    app.send(callback)
    app.send(account)
    let session = try await app.ready(Banking.self, timeout: .seconds(2))
    try await until { host.pending != nil && host.saved.isEmpty }
    #expect(host.opened.isEmpty && host.navigation.isEmpty && host.linked.isEmpty)
    host.pending?.finish()
    try await until { host.linked == [1] && host.navigation == [account] }

    let link = session.spawn(Link(id: 2, host: host))
    try await until { if case .awaiting = link.state { true } else { false } }
    app.send(SceneChange())
    #expect(host.scenes == ["provider", "analytics"])
    app.spawn(Access())
    app.send(URL(string: "demo://bank/2")!)
    try await until { host.pending != nil && host.saved.isEmpty }
    #expect(host.linked == [1])
    host.pending?.finish()
    #expect(try await link.value == 2)
    app.send(callback)
    app.send(account)
    try await until { host.navigation.count == 2 }
    #expect(host.linked == [1, 2])
    #expect(host.opened.count == 1)
    await app.stop()
}

@Test @MainActor func ssoInterceptsBeforeApplicationReadiness() async throws {
    struct Login: Ephemeral {
        var steps: Steps<String, String> {
            Awaiting { code in Step("exchange") { "session-" + code } }
        }
        var events: Events {
            .on(URL.self) { url in
                guard url.host == "sso" else { return .pass }
                return .handled { @MainActor login in
                    login.resume(with: url.lastPathComponent)
                }
            }
        }
    }
    struct Launch: Resident {
        let gate: Gate
        var steps: Startup { Step("login") { await gate.wait() } }
    }
    let app = Hajime.start(Launch(gate: Gate()))
    let login = app.spawn(Login())
    app.send(URL(string: "demo://sso/abc")!)
    #expect(try await login.value == "session-abc")
    #expect(!app.isReady)
    await app.definition.gate.release()
    try await app.ready()
    await app.stop()
}

@Test @MainActor func pushAvailabilitySurvivesRegistrationFailureAndSessionRestart() async throws {
    struct Token: Request { typealias Answer = Int }
    @MainActor final class PushService {
        var token: Int?
        var pending: PendingRequest<Token>?
        func callback(_ result: Result<Int, Problem>) {
            guard case .success(let token) = result else { return }
            self.token = token
            pending?.finish(with: .success(token))
        }
    }
    struct Process: Resident {
        let service: PushService
        var requests: Requests {
            .handle(Token.self) { @MainActor pending in
                if let token = service.token {
                    pending.finish(with: .success(token))
                } else {
                    service.pending = pending
                }
                pending.onStop { @MainActor _ in service.pending = nil }
            }
        }
    }
    struct Profile: Resident, Swappable {
        let log: Log
        var steps: Startup {
            Step("load-profile") { @MainActor in log.entries.append(0) }
            Step("attach-sdk") { @MainActor session in
                let token = try await session.request(Token())
                log.entries.append(token)
            }
        }
    }
    let service = PushService()
    let app = Hajime.start(Process(service: service))
    let log = Log()
    let first = app.spawn(Profile(log: log))
    try await until { service.pending != nil }
    let previous = service.pending
    service.callback(.failure(.offline))
    #expect(!first.isReady)
    let next = app.spawn(first.definition)
    try await until { service.pending != nil && service.pending !== previous }
    service.callback(.success(42))
    try await next.ready(timeout: .seconds(1))
    try await app.spawn(first.definition).ready(timeout: .seconds(1))
    #expect(log.entries == [0, 0, 42, 0, 42])
    await app.stop()
}
