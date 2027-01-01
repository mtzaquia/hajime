import Observation
@testable import SampleAppFeature
import Testing

@MainActor
@Suite("Boot Lab", .timeLimit(.minutes(1)))
struct BootLabTests {
    @Test("An account link boots once and repeated locks wait on distinct prompts")
    func navigation() async {
        let lab = BootLab()
        lab.openAccount()
        await wait { lab.step(.foundation).state != .pending }
        #expect(lab.step(.routing).state == .pending)
        await wait { lab.showAccount }
        #expect(lab.hasRun && !lab.isRunning)
        #expect(lab.step(.routing).state == .completed)
        lab.showAccount = false
        lab.openAccount()
        await wait { lab.showAccount }
        for _ in 0..<2 {
            lab.showAccount = false
            lab.access.setLocked(true)
            lab.openAccount()
            lab.openAccount()
            #expect(!lab.showAccount && lab.access.isLocked)
            lab.access.setLocked(false)
            #expect(!lab.access.isLocked)
            await wait { lab.showAccount }
        }
        #expect(lab.events.filter { $0.message == "Account opened" }.count == 4)
        lab.reset()
        await wait { !lab.isRunning }
        #expect(lab.step(.foundation).state == .pending)
        #expect(!lab.hasRun && !lab.access.isLocked && !lab.showAccount && lab.events.isEmpty)
    }

    @Test("Immediate relock keeps navigation waiting for the new prompt")
    func relockDuringDismissal() async {
        let lab = BootLab()
        lab.access.setLocked(true)
        lab.openAccount()
        await wait { lab.events.contains { $0.message == "Waiting for unlock" } }
        lab.access.setLocked(false)
        lab.access.setLocked(true)
        await wait { !lab.isRunning }
        #expect(lab.events.filter { $0.message == "Waiting for unlock" }.count == 1)
        #expect(lab.access.isLocked && !lab.showAccount)
        lab.access.setLocked(false)
        await wait { lab.showAccount }
        lab.reset()
        await wait { !lab.isRunning }
    }

    @Test("An explicit restart drops a locked link and reset clears the lock")
    func restart() async {
        let lab = BootLab()
        lab.access.setLocked(true)
        lab.openAccount()
        await wait { !lab.isRunning }
        #expect(!lab.showAccount)
        let firstRun = lab.measurements.first?.execution.id
        #expect(firstRun != nil)
        #expect(lab.measurements.first?.execution.name == "Services.Start")
        lab.failFlags = true
        lab.run()
        #expect(lab.step(.routing).state == .pending)
        await wait { lab.hasFailed }
        #expect(lab.step(.flags).state == .failed)
        #expect(Set(lab.measurements.map(\.execution.id)).count == 1)
        #expect(lab.measurements.first?.execution.id != firstRun)
        #expect(lab.measurements.first?.execution.name == "Services.Restart")
        #expect(lab.access.isLocked && !lab.showAccount)
        lab.access.setLocked(false)
        lab.failFlags = false
        lab.run()
        await wait { !lab.isRunning }
        #expect(!lab.showAccount)
        lab.openAccount()
        await wait { lab.showAccount }
        lab.access.setLocked(true)
        lab.reset()
        await wait { !lab.isRunning }
        #expect(!lab.access.isLocked && !lab.showAccount && !lab.hasRun)
    }

    @Test("Navigation waiting for unlock does not retain the lab or its root")
    func releaseLockedNavigation() async {
        var lab: BootLab? = BootLab()
        let released = { [weak lab, weak root = lab?.access.application] in lab == nil && root == nil }
        lab?.access.setLocked(true)
        lab?.openAccount()
        await wait { lab?.isRunning == false }
        #expect(lab?.access.isLocked == true && lab?.showAccount == false)
        lab = nil
        #expect(released())
    }

    @Test("Reset discards pending navigation and releases the old locked tree")
    func resetLockedNavigation() async {
        let lab = BootLab()
        lab.access.setLocked(true)
        let released = { [weak previous = lab.access.application] in previous == nil }
        lab.openAccount()
        await wait { !lab.isRunning }
        #expect(lab.access.isLocked && !lab.showAccount)
        lab.access.setLocked(false)
        lab.reset()
        await wait { !lab.isRunning }
        #expect(!lab.showAccount)
        #expect(lab.events.isEmpty)
        #expect(released())
    }

    private func wait(until predicate: @MainActor () -> Bool) async {
        while !predicate() {
            let (changes, sink) = AsyncStream.makeStream(of: Void.self)
            let ready = withObservationTracking { predicate() } onChange: { sink.finish() }
            if ready || Task.isCancelled { return }
            for await _ in changes {}
        }
    }
}
