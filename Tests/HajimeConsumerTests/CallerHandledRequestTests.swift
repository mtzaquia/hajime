import Hajime
import Testing

@MainActor private final class Sheet {
    var pending: RequestResponder<Void, Int>?
    var stop: Outcome?
    var dismissed = false
}

@Test @MainActor func localHandlerAppliesToOneCallAndKeepsIsolation() async throws {
    struct SignIn: Request {
        typealias Answer = Int
        let account: Int
    }
    struct Host: Resident {
        var requests: Requests {
            .handle(SignIn.self) { $0.finish(with: .success($0.input.account)) }
        }
    }
    let app = Hajime.start(Host())
    let session = app.spawn(Session())
    let sheet = Sheet()
    let account = 42
    let reply: Int = try await session.request { @MainActor pending in
        sheet.pending = pending
        pending.onStop { @MainActor outcome in sheet.stop = outcome }
        #expect(pending.finish(with: .success(account)))
    }
    #expect(reply == 42)
    guard case .finished = sheet.stop else {
        Issue.record("Caller resumed before cleanup")
        return
    }
    #expect(sheet.pending?.finish(with: .success(2)) == false)
    #expect(try await session.request(SignIn(account: 1)) == 1)
    await app.stop()
}

@Test @MainActor func localRequestJoinsCleanupOnInitiationFailure() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    await #expect(throws: Problem.offline) {
        let _: Int = try await app.request { pending in
            pending.onStop { @MainActor outcome in sheet.stop = outcome }
            #expect(pending.finish(with: .success(1)))
            throw Problem.offline
        }
    }
    guard case .failed(let failure) = sheet.stop else {
        Issue.record("Expected failure cleanup")
        return
    }
    #expect(failure.error as? Problem == .offline)
    await #expect(throws: RequestError.abandoned) {
        try await app.request { _ in }
    }
    await app.stop()
}

@Test(arguments: [CancellationReason.reader, .replaced, .explicit, .parentStopped])
@MainActor func firstAcceptedWithdrawalDeterminesCallerAndCleanup(_ first: CancellationReason) async throws {
    let app = Hajime.start(Root())
    let session = app.spawn(Session())
    let sheet = Sheet()
    let dismiss = Gate()
    let caller = Task<Int, any Error> {
        defer { #expect(sheet.dismissed) }
        return try await session.request { @MainActor pending in
            sheet.pending = pending
            pending.onStop { @MainActor outcome in
                #expect(!Task.isCancelled)
                sheet.stop = outcome
                await dismiss.wait()
                sheet.dismissed = true
            }
        }
    }
    try await until { sheet.pending != nil }
    switch first {
    case .reader:
        caller.cancel()
        app.spawn(Session())
    case .replaced:
        app.spawn(Session())
        caller.cancel()
    case .explicit, .parentStopped:
        Task {
            if first == .explicit { await session.stop() } else { await app.stop() }
        }
        try await until { session.outcome != nil }
        caller.cancel()
    }
    #expect(sheet.pending?.finish(with: .success(1)) == false)
    try await until { sheet.stop != nil }
    if case .cancelled(let cause) = sheet.stop {
        #expect(cause == first)
    } else {
        Issue.record("Missing cancellation cause")
    }
    #expect(!session.isTerminal)
    await dismiss.release()
    await #expect(throws: first) { try await caller.value }
    await app.stop()
}

@Test @MainActor func replacementKeepsEarlierCleanupInOrderEvenWhenMiddleCallNeverStarts() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    let dismiss = Gate()
    let first = Task<Int, any Error> {
        try await app.request(key: "login") { @MainActor pending in
            sheet.pending = pending
            pending.onStop { @MainActor outcome in
                sheet.stop = outcome
                await dismiss.wait()
                sheet.dismissed = true
            }
        }
    }
    try await until { sheet.pending != nil }
    let middle = Task {
        try await app.request(key: "login") { pending in
            Issue.record("Superseded while queued")
            pending.finish()
        }
    }
    try await until { sheet.stop != nil }
    #expect(sheet.pending?.finish(with: .success(1)) == false)
    let last = Task<String, any Error> {
        try await app.request(key: "login") { @MainActor pending in
            #expect(sheet.dismissed)
            pending.finish(with: .success("latest"))
        }
    }
    await #expect(throws: CancellationReason.replaced) { try await middle.value }
    #expect(!sheet.dismissed)
    await dismiss.release()
    await #expect(throws: CancellationReason.replaced) { try await first.value }
    #expect(try await last.value == "latest")
    await app.stop()
}

@Test @MainActor func requestKeysAreLocalToExecutionAndOptional() async throws {
    enum Slot { case login, consent }
    let app = Hajime.start(Root())
    let child = app.spawn(Session())
    let keyed = Sheet()
    let unkeyed = Sheet()
    let first = Task<Int, any Error> {
        try await app.request(key: Slot.login) { @MainActor in keyed.pending = $0 }
    }
    let second = Task<Int, any Error> {
        try await app.request { @MainActor in unkeyed.pending = $0 }
    }
    try await until { keyed.pending != nil && unkeyed.pending != nil }
    #expect(try await child.request(key: Slot.login) { $0.finish(with: .success(3)) } == 3)
    #expect(try await app.request(key: Slot.consent) { $0.finish(with: .success(4)) } == 4)
    #expect(try await app.request { $0.finish(with: .success(5)) } == 5)
    #expect(keyed.pending?.finish(with: .success(1)) == true)
    #expect(unkeyed.pending?.finish(with: .success(2)) == true)
    #expect(try await first.value == 1)
    #expect(try await second.value == 2)
    await app.stop()
}

@Test @MainActor func keyedRequestCannotReplaceItselfDuringInitiationOrCleanup() async throws {
    let app = Hajime.start(Root())
    @Sendable func nested() async {
        await #expect(throws: DependencyCycle.self) {
            try await app.request(key: 1, timeout: .seconds(1)) { $0.finish() }
        }
    }
    let answer: Int = try await app.request(key: 1) { pending in
        await nested()
        pending.onStop { _ in await nested() }
        pending.finish(with: .success(1))
    }
    #expect(answer == 1)
    await app.stop()
}

@Test @MainActor func preCancelledAndExpiredCallsLeaveExistingRequestAlone() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    let first = Task<Int, any Error> {
        try await app.request(key: 1) { @MainActor in sheet.pending = $0 }
    }
    try await until { sheet.pending != nil }
    let cancelled = Task {
        try await app.request(key: 1) { _ in Issue.record("Already cancelled") }
    }
    cancelled.cancel()
    await #expect(throws: CancellationReason.reader) { try await cancelled.value }
    await #expect(throws: Timeout.self) {
        try await app.request(key: 1, timeout: .zero) { _ in Issue.record("Already expired") }
    }
    #expect(sheet.pending?.finish(with: .success(1)) == true)
    #expect(try await first.value == 1)
    await app.stop()
    await #expect(throws: CancellationReason.parentStopped) {
        try await app.request { _ in Issue.record("Closed owner") }
    }
}

@Test @MainActor func finalAnswerSurvivesCancellationAndQueuedTimeoutDuringCleanup() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    let dismiss = Gate()
    let first = Task<Int, any Error> {
        try await app.request(key: "login") { @MainActor pending in
            pending.onStop { @MainActor outcome in
                sheet.stop = outcome
                await dismiss.wait()
                sheet.dismissed = true
            }
            pending.finish(with: .success(1))
        }
    }
    try await until { sheet.stop != nil }
    first.cancel()
    await #expect(throws: Timeout.self) {
        try await app.request(key: "login", timeout: .milliseconds(20)) { _ in
            Issue.record("Started before the previous sheet was dismissed")
        }
    }
    #expect(!sheet.dismissed)
    await dismiss.release()
    #expect(try await first.value == 1)
    #expect(sheet.dismissed)
    await app.stop()
}

@Test @MainActor func localHandlerCanFinishFromAnSDKExecutorWithADomainFailure() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    await #expect(throws: Problem.offline) {
        let _: Int = try await app.request { @MainActor pending in
            sheet.pending = pending
            pending.onStop { @MainActor outcome in sheet.stop = outcome }
            await Task.detached {
                #expect(pending.finish(with: .failure(Problem.offline)))
                #expect(!pending.finish(with: .success(2)))
            }.value
        }
    }
    guard case .failed(let failure) = sheet.stop else {
        Issue.record("Expected failure cleanup")
        return
    }
    #expect(failure.error as? Problem == .offline)
    await app.stop()
}

@Test @MainActor func sdkCallbackInfersAnswerAndVoidNeedsNoAnnotation() async throws {
    let app = Hajime.start(Root())
    @Sendable func present(_ callback: @escaping @Sendable (Result<String, any Error>) -> Void) {
        callback(.success("confirmed"))
    }
    let reply = try await app.request { pending in
        present { result in pending.finish(with: result) }
    }
    #expect(reply == "confirmed")

    let sheet = Sheet()
    try await app.request { pending in
        pending.onStop { @MainActor _ in sheet.dismissed = true }
        pending.finish()
    }
    #expect(sheet.dismissed)
    await app.stop()
}
