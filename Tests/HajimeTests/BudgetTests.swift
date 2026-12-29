import Testing

@testable import Hajime

@Test func deadlineDoesNotDependOnTimerScheduling() async throws {
    let early = Budget(.milliseconds(30))
    let late = Budget(.milliseconds(30))
    early.close()
    try await Task.sleep(for: .milliseconds(50))
    // Simulate a delayed timer by closing after expiry without a timer task.
    late.close()
    #expect(!early.released)
    #expect(late.released)
}
