import Foundation
import Testing

@testable import Hajime

@Test @MainActor func onlyTheLastRequestEndsTheWait() async {
    let feed = ProgressFeed()
    let step = UUID()
    feed.begin(step, "prompt", nil)
    let live = feed.stream()
    #expect(feed.beginWaiting(step))
    #expect(feed.beginWaiting(step))
    feed.endWaiting(step)
    guard case .waiting = feed.observedSnapshot.first?.phase else {
        Issue.record("The second request still needs an answer")
        return
    }
    feed.endWaiting(step)
    feed.finish()

    var updates = live.makeAsyncIterator()
    guard case .running = await updates.next()?.phase,
          case .waiting = await updates.next()?.phase,
          case .running = await updates.next()?.phase else {
        Issue.record("Expected one wait followed by one return to running")
        return
    }
    #expect(await updates.next() == nil)
}

@Test(arguments: [true, false])
@MainActor func requestTransitionReleasesAnExpiredBudgetBeforeItsTimer(endingWait: Bool) async throws {
    let feed = ProgressFeed()
    let budget = Budget(.milliseconds(100))
    let step = UUID()
    let sibling = UUID()
    feed.begin(step, "prompt", budget)
    feed.begin(sibling, "prompt", budget)
    #expect(feed.beginWaiting(sibling))
    if endingWait { #expect(feed.beginWaiting(step)) }

    // Let the deadline pass without scheduling the budget's timer.
    try await Task.sleep(until: budget.deadline, clock: .continuous)
    if endingWait {
        feed.endWaiting(step)
    } else {
        #expect(!feed.beginWaiting(step))
    }
    for entry in feed.observedSnapshot {
        guard case .continuing = entry.phase else {
            Issue.record("Expected continuing before the timer, got \(entry.phase)")
            continue
        }
    }

    let replay = feed.stream()
    feed.released(budget)
    feed.endWaiting(sibling)
    feed.finish()
    var ids: [UUID] = []
    for await entry in replay { ids.append(entry.id) }
    #expect(ids == [step, sibling])
}
