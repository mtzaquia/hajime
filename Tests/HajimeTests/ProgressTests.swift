import Foundation
import Testing

@testable import Hajime

@Test @MainActor func onlyTheLastRequestEndsTheWait() async {
    let feed = ProgressFeed()
    let step = UUID()
    feed.begin(step, "prompt", nil)
    let live = feed.stream()
    let first = AnswerChannel<Void>()
    let second = AnswerChannel<Int>()
    #expect(first.prepared())
    #expect(second.prepared())
    feed.beginWaiting(step, for: first)
    feed.beginWaiting(step, for: second)
    #expect(first.reserve(.success(())))
    guard case .waiting = feed.observedSnapshot.first?.phase else {
        Issue.record("The second request still needs an answer")
        return
    }
    let partial = feed.stream()
    feed.endWaiting(step, for: first)
    #expect(await Task.detached { second.reserve(.success(42)) }.value)
    guard case .running = feed.observedSnapshot.first?.phase else {
        Issue.record("The last answer has already been accepted")
        return
    }
    let answered = feed.stream()
    feed.endWaiting(step, for: second)
    feed.finish()

    var updates = live.makeAsyncIterator()
    guard case .running = await updates.next()?.phase,
          case .waiting = await updates.next()?.phase,
          case .running = await updates.next()?.phase else {
        Issue.record("Expected one wait followed by one return to running")
        return
    }
    #expect(await updates.next() == nil)
    var halfway = partial.makeAsyncIterator()
    var late = answered.makeAsyncIterator()
    guard case .waiting = await halfway.next()?.phase,
          case .running = await halfway.next()?.phase,
          case .running = await late.next()?.phase else {
        Issue.record("Each subscription should start at the current phase")
        return
    }
    #expect(await halfway.next() == nil)
    #expect(await late.next() == nil)
}

@Test @MainActor func aNewWaitCanStartBeforeTheOldAnswerIsConsumed() async {
    let feed = ProgressFeed()
    let step = UUID()
    feed.begin(step, "prompt", nil)
    let first = AnswerChannel<Void>()
    let next = AnswerChannel<Void>()
    #expect(first.prepared())
    feed.beginWaiting(step, for: first)
    let live = feed.stream()
    #expect(first.reserve(.success(())))
    #expect(next.prepared())
    feed.beginWaiting(step, for: next)
    feed.endWaiting(step, for: first)
    guard case .waiting = feed.observedSnapshot.first?.phase else {
        Issue.record("Consuming the first answer ended the new wait")
        return
    }
    next.withdraw()
    let afterWithdrawal = feed.stream()
    feed.endWaiting(step, for: next)
    feed.finish()

    var updates = live.makeAsyncIterator()
    var replay = afterWithdrawal.makeAsyncIterator()
    guard case .waiting = await updates.next()?.phase,
          case .running = await updates.next()?.phase,
          case .waiting = await updates.next()?.phase,
          case .running = await updates.next()?.phase,
          case .running = await replay.next()?.phase else {
        Issue.record("Expected two distinct waits and a current replay")
        return
    }
    #expect(await updates.next() == nil)
    #expect(await replay.next() == nil)
}

@Test(arguments: [true, false])
@MainActor func requestTransitionReleasesAnExpiredBudgetBeforeItsTimer(endingWait: Bool) async throws {
    let feed = ProgressFeed()
    let budget = Budget(.milliseconds(100))
    let step = UUID()
    let sibling = UUID()
    feed.begin(step, "prompt", budget)
    feed.begin(sibling, "prompt", budget)
    let prompt = AnswerChannel<Void>()
    let other = AnswerChannel<Void>()
    #expect(other.prepared())
    feed.beginWaiting(sibling, for: other)
    if endingWait {
        #expect(prompt.prepared())
        feed.beginWaiting(step, for: prompt)
    }

    // Let the deadline pass without scheduling the budget's timer.
    try await Task.sleep(until: budget.deadline, clock: .continuous)
    if endingWait {
        #expect(prompt.reserve(.success(())))
        let afterAnswer = feed.stream()
        feed.endWaiting(step, for: prompt)
        var replay = afterAnswer.makeAsyncIterator()
        guard case .continuing = await replay.next()?.phase else {
            Issue.record("The budget expired before the answer")
            return
        }
    } else {
        #expect(prompt.prepared())
        feed.beginWaiting(step, for: prompt)
    }
    for entry in feed.observedSnapshot {
        guard case .continuing = entry.phase else {
            Issue.record("Expected continuing before the timer, got \(entry.phase)")
            continue
        }
    }

    let replay = feed.stream()
    feed.released(budget)
    #expect(other.reserve(.success(())))
    feed.endWaiting(sibling, for: other)
    feed.finish()
    var ids: [UUID] = []
    for await entry in replay { ids.append(entry.id) }
    #expect(ids == [step, sibling])
}
