import Hajime
import Observation
import Testing

@MainActor private final class Sheet {
    var pending: Reply<Int>?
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
            .handle(SignIn.self) { request, reply in reply.finish(with: .success(request.account)) }
        }
    }
    let app = Hajime.start(Host())
    let session = app.spawn(Session())
    let sheet = Sheet()
    let account = 42
    let reply: Int = try await session.perform { @MainActor pending in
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

@Test @MainActor func callbackJoinsCleanupOnInitiationFailure() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    await #expect(throws: Problem.offline) {
        let _: Int = try await app.perform { pending in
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
        try await app.perform { _ in }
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
        return try await session.perform { @MainActor pending in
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
        try await app.perform(key: "login") { @MainActor pending in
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
        try await app.perform(key: "login") { pending in
            Issue.record("Superseded while queued")
            pending.finish()
        }
    }
    try await until { sheet.stop != nil }
    #expect(sheet.pending?.finish(with: .success(1)) == false)
    let last = Task<String, any Error> {
        try await app.perform(key: "login") { @MainActor pending in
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

@Test @MainActor func operationKeysAreLocalToExecutionAndOptional() async throws {
    enum Slot { case login, consent }
    let app = Hajime.start(Root())
    let child = app.spawn(Session())
    let keyed = Sheet()
    let unkeyed = Sheet()
    let first = Task<Int, any Error> {
        try await app.perform(key: Slot.login) { @MainActor in keyed.pending = $0 }
    }
    let second = Task<Int, any Error> {
        try await app.perform { @MainActor in unkeyed.pending = $0 }
    }
    try await until { keyed.pending != nil && unkeyed.pending != nil }
    #expect(try await child.perform(key: Slot.login) { $0.finish(with: .success(3)) } == 3)
    #expect(try await app.perform(key: Slot.consent) { $0.finish(with: .success(4)) } == 4)
    #expect(try await app.perform { $0.finish(with: .success(5)) } == 5)
    #expect(keyed.pending?.finish(with: .success(1)) == true)
    #expect(unkeyed.pending?.finish(with: .success(2)) == true)
    #expect(try await first.value == 1)
    #expect(try await second.value == 2)
    await app.stop()
}

@Test @MainActor func keyedOperationCannotReplaceItselfDuringInitiationOrCleanup() async throws {
    let app = Hajime.start(Root())
    @Sendable func nested() async {
        await #expect(throws: DependencyCycle.self) {
            try await app.perform(key: 1, timeout: .seconds(1)) { $0.finish() }
        }
    }
    let answer: Int = try await app.perform(key: 1) { pending in
        await nested()
        pending.onStop { _ in await nested() }
        pending.finish(with: .success(1))
    }
    #expect(answer == 1)
    await app.stop()
}

@Test @MainActor func preCancelledAndExpiredCallsLeaveExistingOperationAlone() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    let first = Task<Int, any Error> {
        try await app.perform(key: 1) { @MainActor in sheet.pending = $0 }
    }
    try await until { sheet.pending != nil }
    let cancelled = Task {
        try await app.perform(key: 1) { _ in Issue.record("Already cancelled") }
    }
    cancelled.cancel()
    await #expect(throws: CancellationReason.reader) { try await cancelled.value }
    await #expect(throws: Timeout.self) {
        try await app.perform(key: 1, timeout: .zero) { _ in Issue.record("Already expired") }
    }
    #expect(sheet.pending?.finish(with: .success(1)) == true)
    #expect(try await first.value == 1)
    await app.stop()
    await #expect(throws: CancellationReason.parentStopped) {
        try await app.perform { _ in Issue.record("Closed owner") }
    }
}

@Test @MainActor func finalAnswerSurvivesCancellationAndQueuedTimeoutDuringCleanup() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    let dismiss = Gate()
    let first = Task<Int, any Error> {
        try await app.perform(key: "login") { @MainActor pending in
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
        try await app.perform(key: "login", timeout: .milliseconds(20)) { _ in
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
        let _: Int = try await app.perform { @MainActor pending in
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
    let reply = try await app.perform { pending in
        present { result in pending.finish(with: result) }
    }
    #expect(reply == "confirmed")

    let sheet = Sheet()
    try await app.perform { pending in
        pending.onStop { @MainActor _ in sheet.dismissed = true }
        pending.finish()
    }
    #expect(sheet.dismissed)
    await app.stop()
}

@Test @MainActor func callbackAndSplitEphemeralKeepSeparateIdentitiesAndReaders() async throws {
    struct Link: Ephemeral, Swappable {
        let id: String
        var steps: Steps<Int, Int> {
            Awaiting { .handled($0) } then: { answer in
                Step("return") { answer }
            }
        }
    }

    let app = Hajime.start(Root())
    let sheet = Sheet()
    let link = app.spawn(Link(id: "login"))
    let caller = Task<Int, any Error> {
        try await app.perform(key: "login") { @MainActor in sheet.pending = $0 }
    }
    try await until { sheet.pending != nil }
    #expect(app[Link.self, id: "login"] === link)
    #expect(app.spawn(Link(id: "login"), from: .awaiting) === link)

    let replacement = app.spawn(Link(id: "login"))
    await #expect(throws: CancellationReason.replaced) { try await link.value }
    let reader = Task { try await replacement.value }
    reader.cancel()
    await #expect(throws: CancellationReason.reader) { try await reader.value }
    app.send(42)
    #expect(try await replacement.value == 42)
    #expect(sheet.pending?.finish(with: .success(7)) == true)
    #expect(try await caller.value == 7)
    await app.stop()
}

@Test @MainActor func replacingAnEphemeralJoinsItsCallbackBeforeOpeningTheNextOne() async throws {
    struct Login: Ephemeral, Swappable {
        let sheet: Sheet
        let dismiss: Gate
        let log: Log
        let attempt: Int

        var steps: Steps<Int> {
            Step("present") { execution in
                try await execution.perform(key: "sheet") { @MainActor pending in
                    log.entries.append(attempt)
                    sheet.pending = pending
                    pending.onStop { @MainActor outcome in
                        sheet.stop = outcome
                        await dismiss.wait()
                        log.entries.append(10 + attempt)
                    }
                }
            }
        }

        @MainActor func onStop(_ outcome: Outcome) async {
            log.entries.append(20 + attempt)
        }
    }

    let app = Hajime.start(Root())
    let log = Log()
    let dismiss = Gate()
    let first = Sheet()
    let second = Sheet()
    let login = app.spawn(Login(sheet: first, dismiss: dismiss, log: log, attempt: 1))
    try await until { first.pending != nil }
    let next = app.spawn(Login(sheet: second, dismiss: dismiss, log: log, attempt: 2))
    #expect(first.pending?.finish(with: .success(1)) == false)
    try await until { first.stop != nil }
    #expect(log.entries == [1])
    #expect(second.pending == nil)
    #expect(!login.isTerminal)
    if case .cancelled(let reason) = first.stop {
        #expect(reason == .replaced)
    } else {
        Issue.record("The request lost the owner's replacement reason")
    }
    await dismiss.release()
    try await until { second.pending != nil }
    #expect(log.entries == [1, 11, 21, 2])
    #expect(second.pending?.finish(with: .success(2)) == true)
    #expect(try await next.value == 2)
    #expect(log.entries == [1, 11, 21, 2, 12, 22])
    await app.stop()
}

@Test @MainActor func storedReplyObservesStopAndJoinsDismissal() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    let dismiss = Gate()
    let task = Task<Int, any Error> {
        try await app.perform { @MainActor reply in
            sheet.pending = reply
            reply.onStop { @MainActor outcome in
                sheet.stop = outcome
                await dismiss.wait()
                sheet.dismissed = true
            }
        }
    }
    try await until { sheet.pending != nil }
    let reply: Execution<Result<Int, any Error>> = try #require(sheet.pending)
    let log = Log()
    withObservationTracking {
        _ = reply.outcome
    } onChange: {
        MainActor.assumeIsolated { log.entries.append(1) }
    }
    withObservationTracking {
        _ = reply.isTerminal
    } onChange: {
        MainActor.assumeIsolated { log.entries.append(2) }
    }
    let stop = Task {
        await reply.stop()
        #expect(sheet.dismissed)
        #expect(reply.isTerminal)
    }
    try await until { sheet.stop != nil }
    #expect(log.entries == [1])
    #expect(!reply.isTerminal)
    #expect(!reply.finish(with: .success(1)))
    await dismiss.release()
    await stop.value
    await #expect(throws: CancellationReason.explicit) { try await task.value }
    #expect(log.entries == [1, 2])
    if case .cancelled(let reason) = reply.outcome {
        #expect(reason == .explicit)
    } else {
        Issue.record("Missing reply cancellation")
    }
    await reply.stop()
    #expect(app.outcome == nil)
    await app.stop()
}

@Test @MainActor func replyStopFromItsOwnHandlerAndCleanupDoesNotSelfJoin() async throws {
    struct Dismiss: Request {}
    struct Provider: Resident {
        let log: Log
        var requests: Requests {
            .handle(Dismiss.self) { @MainActor reply in
                reply.onStop { @MainActor _ in
                    await reply.stop()
                    log.entries.append(1)
                }
                await reply.stop()
                #expect(!reply.finish())
            }
        }
    }
    let app = Hajime.start(Provider(log: Log()))
    await #expect(throws: CancellationReason.explicit) { try await app.request(Dismiss()) }
    #expect(app.definition.log.entries == [1])
    await app.stop()
}

@Test @MainActor func performAsyncReturnsTheOriginalValueAndFailure() async throws {
    let app = Hajime.start(Root())
    let log = Log()
    let value = try await app.perform { @MainActor in
        log.entries.append(1)
        return "profile"
    }
    #expect(value == "profile")
    #expect(log.entries == [1])
    await #expect(throws: Problem.offline) {
        try await app.perform { throw Problem.offline }
    }
    await #expect(throws: Timeout.self) {
        try await app.perform(timeout: .milliseconds(20)) { try await Task.sleep(for: .seconds(30)) }
    }
    await app.stop()
}

@Test(arguments: [CancellationReason.reader, .explicit, .replaced])
@MainActor func plainWorkIsCancelledAndJoined(_ reason: CancellationReason) async throws {
    let app = Hajime.start(Root())
    let log = Log()
    let gate = Gate()
    let task = Task {
        defer { #expect(log.entries.contains(2)) }
        try await app.perform(key: "login") { @MainActor in
            log.entries.append(1)
            do { try await Task.sleep(for: .seconds(30)) } catch {
                #expect(Task.isCancelled)
                await gate.wait()
                log.entries.append(2)
                throw error
            }
        }
    }
    try await until { log.entries == [1] }
    let replacement = Task {
        switch reason {
        case .reader: task.cancel()
        case .explicit: await app.stop()
        case .replaced:
            try await app.perform(key: "login") { @MainActor reply in
                #expect(log.entries == [1, 2])
                reply.finish()
            }
        case .parentStopped: Issue.record("Unexpected cause")
        }
    }
    await gate.release()
    await #expect(throws: reason) { try await task.value }
    try await replacement.value
    await app.stop()
}

@Test @MainActor func asyncWorkCanReplaceCallbackOnlyAfterCleanup() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    let dismiss = Gate()
    let first = Task<Int, any Error> {
        try await app.perform(key: 1) { @MainActor reply in
            sheet.pending = reply
            reply.onStop { @MainActor outcome in
                sheet.stop = outcome
                await dismiss.wait()
                sheet.dismissed = true
            }
        }
    }
    try await until { sheet.pending != nil }
    let second = Task {
        try await app.perform(key: 1) { @MainActor in
            #expect(sheet.dismissed)
            return "next"
        }
    }
    try await until { sheet.stop != nil }
    #expect(sheet.pending?.finish(with: .success(0)) == false)
    await dismiss.release()
    await #expect(throws: CancellationReason.replaced) { try await first.value }
    #expect(try await second.value == "next")
    await app.stop()
}

@Test @MainActor func lateDismissalCanUnblockSetupAndMustFinishBeforeDelivery() async throws {
    let app = Hajime.start(Root())
    let sheet = Sheet()
    let register = Gate()
    let unblock = Gate()
    let dismiss = Gate()
    let call = Task<Int, any Error> {
        defer { #expect(sheet.dismissed) }
        return try await app.perform { @MainActor reply in
            sheet.pending = reply
            await register.wait()
            reply.onStop { @MainActor outcome in
                sheet.stop = outcome
                await unblock.release()
                await dismiss.wait()
                sheet.dismissed = true
            }
            await unblock.wait()
        }
    }
    try await until { sheet.pending != nil }
    call.cancel()
    try await until { sheet.pending?.outcome != nil }
    await register.release()
    try await until { sheet.stop != nil }
    #expect(sheet.pending?.isTerminal == false)
    await dismiss.release()
    await #expect(throws: CancellationReason.reader) { try await call.value }
    #expect(sheet.pending?.isTerminal == true)
    await app.stop()
}

@Test @MainActor func completingAPredecessorKeepsTheReplacementOwned() async throws {
    let app = Hajime.start(Root())
    let first = Sheet()
    let second = Sheet()
    let original = Task<Int, any Error> {
        try await app.perform(key: "login") { @MainActor in first.pending = $0 }
    }
    try await until { first.pending != nil }
    let replacement = Task<Int, any Error> {
        try await app.perform(key: "login") { @MainActor reply in
            second.pending = reply
            reply.onStop { @MainActor _ in second.dismissed = true }
        }
    }
    await #expect(throws: CancellationReason.replaced) { try await original.value }
    try await until { second.pending != nil }
    await app.stop()
    #expect(second.dismissed)
    #expect(second.pending?.finish(with: .success(1)) == false)
    await #expect(throws: CancellationReason.explicit) { try await replacement.value }
}
