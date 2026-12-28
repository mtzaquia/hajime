//
//  Copyright (c) 2026 @mtzaquia
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

import Foundation
import os

/// Shared execution diagnostics and process-wide configuration.
public enum Hajime {
    /// A failure from a cycle or plan.
    ///
    /// The original ``error`` is retained so an application can map its own
    /// errors to presentation. ``errorType`` is the privacy-safe concrete type
    /// name Hajime uses for diagnostics. Hajime does not convert the error to a
    /// description or expose its associated values as metadata.
    public struct Failure: Sendable {
        /// The original error thrown during execution.
        public let error: any Error

        /// The concrete error type name without a description or payload.
        public let errorType: String

        init(_ error: any Error) {
            self.error = error
            errorType = hajimeErrorType(error)
        }
    }

    /// The amount of orchestration detail emitted in debug builds.
    public enum DebugLogLevel: Equatable, Sendable {
        /// Disables optional lifecycle logs while retaining failure and teardown warnings.
        case off

        /// Logs boot, step and readiness-release outcomes
        /// with elapsed timings for readiness, scheduling, and background work.
        case normal

        /// Adds operation timings and parallel boundaries.
        case trace
    }

    private nonisolated static let debugLock =
        OSAllocatedUnfairLock(initialState: DebugLogLevel.off)

    /// Controls the process-wide diagnostics emitted by Hajime in debug builds.
    ///
    /// Logging is ``DebugLogLevel/off`` by default, and reads and writes are safe
    /// from concurrent tasks. Each boot execution receives a trace identifier
    /// inherited by its steps. Diagnostic calls are compiled out when the
    /// Hajime module is built without `DEBUG`. Non-fatal failure and prolonged teardown warnings
    /// remain enabled at every level and in release builds.
    ///
    /// ```swift
    /// Hajime.debug = .trace
    /// ```
    public nonisolated static var debug: DebugLogLevel {
        get { debugLock.withLock { $0 } }
        set { debugLock.withLock { $0 = newValue } }
    }
}

nonisolated let hajimeLog = Logger(
    subsystem: "eu.lelfe.hajime",
    category: "Hajime"
)

enum HajimeLogTrace {
    @TaskLocal static var id: String?

    static func withNewID<Result>(
        _ identifier: String? = nil,
        _ operation: nonisolated(nonsending) () async throws -> Result
    ) async rethrows -> Result {
#if DEBUG
        let id = identifier ?? String(UUID().uuidString.prefix(8))
        return try await $id.withValue(id, operation: operation)
#else
        return try await operation()
#endif
    }
}

enum HajimeLogEvent {
    case timing(Instrumentation.Measurement)
    case bootStarted(stepCount: Int)
    case bootSucceeded
    case bootCancelled
    case bootFailed(error: any Error)
    case stepStarted(name: String, priority: TaskPriority)
    case stepSucceeded(name: String)
    case stepCancelled(name: String)
    case stepFailed(name: String, error: any Error)
    case stepReleasedReadiness(name: String, after: Duration?)
    case parallelStarted(childCount: Int)
    case parallelSucceeded(childCount: Int)
    case parallelCancelled(childCount: Int)
    case parallelFailed(childCount: Int, error: any Error)
    var logLevel: Hajime.DebugLogLevel {
        switch self {
        case .timing(let measurement):
            measurement.scope.timingLogLevel
        case .bootStarted,
             .bootSucceeded,
             .bootCancelled,
             .bootFailed,
             .stepStarted,
             .stepSucceeded,
             .stepCancelled,
             .stepFailed,
             .stepReleasedReadiness:
            .normal

        case .parallelStarted,
             .parallelSucceeded,
             .parallelCancelled,
             .parallelFailed:
            .trace
        }
    }

    var message: String {
        let trace = HajimeLogTrace.id.map { "[\($0)]" } ?? ""

        return switch self {
        case .timing(let measurement):
            "[timing][\(String(measurement.runID.uuidString.prefix(8)))] • measured | "
                + "name=\(measurement.name.debugDescription) attempt=\(measurement.attempt) "
                + "\(measurement.scope.timingDescription) start=\(measurement.startOffset.hajimeDescription) "
                + "elapsed=\(measurement.duration.hajimeDescription) outcome=\(measurement.outcome.signpostDescription)"
        case let .bootStarted(stepCount):
            "[boot]\(trace) → started | steps=\(stepCount)"
        case .bootSucceeded:
            "[boot]\(trace) ✓ completed"
        case .bootCancelled:
            "[boot]\(trace) • cancelled"
        case let .bootFailed(error):
            "[boot]\(trace) ✗ failed | error=\(hajimeErrorType(error))"
        case let .stepStarted(name, priority):
            "[step]\(trace) → started | step=\(name.debugDescription) priority=\(priority.hajimeDescription)"
        case let .stepSucceeded(name):
            "[step]\(trace) ✓ completed | step=\(name.debugDescription)"
        case let .stepCancelled(name):
            "[step]\(trace) • cancelled | step=\(name.debugDescription)"
        case let .stepFailed(name, error):
            "[step]\(trace) ✗ failed | step=\(name.debugDescription) error=\(hajimeErrorType(error))"
        case let .stepReleasedReadiness(name, duration):
            "[step]\(trace) ↗ released readiness | step=\(name.debugDescription) after=\(duration?.hajimeDescription ?? "immediate")"
        case let .parallelStarted(childCount):
            "[parallel]\(trace) → started | children=\(childCount)"
        case let .parallelSucceeded(childCount):
            "[parallel]\(trace) ✓ completed | children=\(childCount)"
        case let .parallelCancelled(childCount):
            "[parallel]\(trace) • cancelled | children=\(childCount)"
        case let .parallelFailed(childCount, error):
            "[parallel]\(trace) ✗ failed | children=\(childCount) error=\(hajimeErrorType(error))"
        }
    }
}

enum HajimeWarning {
    case queuedEvents(count: Int)
    case eventFailure(errorType: String)
    case planFailure(name: String, errorType: String)
    case slowCycleStop
    case slowReadiness(name: String, missing: Bool)
    case nonFatalFailure(step: String, attempt: UInt64, errorType: String)
    case slowTeardown(boot: String, attempt: UInt64, elapsed: Duration, steps: [String])

    var message: String {
        switch self {
        case .queuedEvents(let count):
            "[cycle] waiting for readiness | queued=\(count)"
        case .eventFailure(let errorType):
            "[cycle] event plan failed | error=\(errorType)"
        case let .planFailure(name, errorType):
            "[cycle] submitted plan failed | name=\(name.debugDescription) error=\(errorType)"
        case let .slowReadiness(name, missing):
            "[cycle] readiness pending after five seconds | name=\(name.debugDescription) "
                + "phase=\(missing ? "missing" : "initializing")"
        case .slowCycleStop:
            "[cycle] teardown pending after five seconds"
        case let .slowTeardown(boot, attempt, elapsed, steps):
            "[boot] ⚠︎ teardown pending | boot=\(boot.debugDescription) attempt=\(attempt) "
                + "elapsed=\(elapsed.hajimeDescription) active=\(steps)"
        case let .nonFatalFailure(step, attempt, errorType):
            "[step] ⚠︎ non-fatal failure | step=\(step.debugDescription) attempt=\(attempt) error=\(errorType)"
        }
    }
}

extension Logger {
    func hajimeDebug(_ event: @autoclosure () -> HajimeLogEvent) {
#if DEBUG
        let configuredLevel = Hajime.debug
        guard configuredLevel != .off else { return }

        let event = event()
        guard configuredLevel.includes(event.logLevel) else { return }
        debug("\(event.message, privacy: .public)")
#endif
    }

    func hajimeWarning(_ event: @autoclosure () -> HajimeWarning) {
        let message = event().message
        warning("\(message, privacy: .public)")
    }
}

extension Hajime.DebugLogLevel {
    func includes(_ eventLevel: Self) -> Bool {
        switch (self, eventLevel) {
        case (.trace, _), (.normal, .normal), (.off, .off):
            true
        default:
            false
        }
    }
}

extension TaskPriority {
    var hajimeDescription: String {
        if self == .userInitiated { return "user_initiated" }
        if self == .medium { return "medium" }
        if self == .utility { return "utility" }
        if self == .background { return "background" }
        if rawValue == 0 { return "unspecified" }
        return "raw_\(rawValue)"
    }
}

func hajimeErrorType(_ error: any Error) -> String {
    String(describing: type(of: error))
}

private extension Duration {
    var hajimeDescription: String {
        let components = self.components
        let seconds = Double(components.seconds)
            + Double(components.attoseconds) / 1e18
        return String(format: "%.3fs", seconds)
    }
}

extension Instrumentation.Measurement.Scope {
    var timingLogLevel: Hajime.DebugLogLevel {
        switch self {
        case .bootstrap, .plan, .scheduling, .step, .background, .readinessBudget:
            .normal
        case .operation, .parallel:
            .trace
        }
    }

    var timingDescription: String {
        switch self {
        case .bootstrap:
            "scope=bootstrap"
        case .plan:
            "scope=plan"
        case .scheduling:
            "scope=scheduling"
        case let .step(name, priority):
            "scope=step step=\(name.debugDescription) priority=\(priority.hajimeDescription)"
        case .operation(let step):
            "scope=operation step=\(step.debugDescription)"
        case .parallel:
            "scope=parallel"
        case .background(let steps):
            "scope=background steps=\(steps.debugDescription)"
        case .readinessBudget(let steps):
            "scope=readiness_budget steps=\(steps.debugDescription)"
        }
    }
}
