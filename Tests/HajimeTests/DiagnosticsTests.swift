import Foundation
import Testing

@testable import Hajime

private struct Session: Resident {}

private let execution = ExecutionInfo(
    Session(),
    parentID: nil,
    id: UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!
)

@Test func diagnosticLevels() {
    let normal: [LogEvent] = [
        .began(.startup), .ended(.execution, .succeeded, .zero),
        .skipped("optional"), .restored, .stopping(.replaced),
    ]
    let trace: [LogEvent] = [
        .replacing(UUID()), .parallel(count: 2, started: true), .queued, .routed(passes: true),
    ]
    for event in normal + trace {
        #expect(!Hajime.DebugLogLevel.off.includes(event.level))
        #expect(Hajime.DebugLogLevel.trace.includes(event.level))
    }
    #expect(normal.allSatisfy { Hajime.DebugLogLevel.normal.includes($0.level) })
    #expect(trace.allSatisfy { !Hajime.DebugLogLevel.normal.includes($0.level) })
}

@Test func diagnosticsUseExecutionIDsAndSanitizedMetadata() {
    enum PrivateError: Error { case denied(token: String) }
    let error = PrivateError.denied(token: "secret-value")
    let failed = LogEvent.ended(.request(name: "Authorize"), .init(error), .milliseconds(250))
    let line = failed.message(for: execution)
    #expect(line.hasPrefix("[request][12345678] ✗ failed error="))
    #expect(line.contains("PrivateError"))
    #expect(!line.contains("secret-value"))
    #expect(!line.contains("denied"))
    #expect(LogEvent.began(.startup).message(for: execution) == #"[startup][12345678] → started cycle="Session""#)
    #expect(
        LogEvent.skipped("a\"b\nc").message(for: execution)
            == #"[step][12345678] ⊘ skipped step="a\"b\nc" cycle="Session""#
    )
    #expect(
        LogEvent.routed(passes: false).message(for: execution)
            == #"[event][12345678] ✓ handled cycle="Session""#
    )
    let other = ExecutionInfo(Session(), parentID: execution.id)
    #expect(LogEvent.queued.message(for: other) != LogEvent.queued.message(for: execution))
}

@Test func diagnosticsUseTheRegisteredCycleName() {
    struct Provider: Resident {
        let name: String
    }
    let info = ExecutionInfo(Provider(name: "Bank.Connect"), parentID: nil)
    #expect(LogEvent.began(.startup).message(for: info).hasSuffix(#"cycle="Bank.Connect""#))
}

@Test func processWideLoggingIsLazyAndSafeAcrossActors() async {
    let previous = Hajime.debug
    defer { Hajime.debug = previous }
    #expect(previous == .off)
    let level = await Task.detached {
        Hajime.debug = .normal
        return Hajime.debug
    }.value
    #expect(level == .normal)
    await withTaskGroup(of: Void.self) { group in
        for level in [Hajime.DebugLogLevel.normal, .off, .trace] {
            group.addTask {
                for _ in 0..<100 {
                    Hajime.debug = level
                    _ = Hajime.debug
                }
            }
        }
    }

    let timing = Timing(info: execution, configuration: .disabled)
    Hajime.debug = .off
    var calls = 0
    func event() -> LogEvent {
        calls += 1
        return .began(.startup)
    }
    execution.log(event())
    #expect(calls == 0)
    #expect(timing.begin(.startup) == nil)
    Hajime.debug = .trace
    execution.log(event())
    let span = timing.begin(.startup)
    #if DEBUG
    #expect(calls == 1)
    #expect(span != nil)
    #else
    #expect(calls == 0)
    #expect(span == nil)
    #endif
    span?.finish(.succeeded)
}
