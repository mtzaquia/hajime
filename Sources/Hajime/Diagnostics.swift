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

extension Hajime {
    /// The amount of lifecycle detail emitted in debug builds.
    public enum DebugLogLevel: Equatable, Sendable {
        /// Suppress optional diagnostics. Operational warnings remain enabled.
        case off
        /// Follow startup, steps, readiness, requests, suspension and cleanup.
        case normal
        /// Include parallel branches, replacement and event routing decisions.
        case trace

        func includes(_ level: Self) -> Bool {
            self == .trace || self == level
        }
    }

    private static let debugLock = OSAllocatedUnfairLock(initialState: DebugLogLevel.off)

    /// Controls process-wide unified logging from any actor. Defaults to `.off`.
    ///
    /// Set `Hajime.debug = .normal` before starting the root. Optional logs
    /// compile out of release builds. Step names are public diagnostic labels.
    public static var debug: DebugLogLevel {
        get { debugLock.withLock { $0 } }
        set { debugLock.withLock { $0 = newValue } }
    }
}

private let diagnostics = Logger(subsystem: "eu.lelfe.hajime", category: "Hajime")

extension ExecutionInfo {
    func log(_ event: @autoclosure () -> LogEvent) {
        #if DEBUG
        let level = Hajime.debug
        guard level != .off else { return }
        let event = event()
        guard level.includes(event.level) else { return }
        diagnostics.debug("\(event.message(for: self), privacy: .public)")
        #endif
    }
}

// Only execution metadata crosses this boundary. Never pass a callback,
// request payload, business ID or original error to the renderer.
enum LogEvent {
    case began(Instrumentation.Scope)
    case ended(Instrumentation.Scope, Instrumentation.Measurement.Outcome, Duration)
    case skipped(String)
    case restored
    case stopping(CancellationReason)
    case replacing(UUID)
    case parallel(count: Int, started: Bool)
    case queued
    case routed(passes: Bool)

    var level: Hajime.DebugLogLevel {
        switch self {
        case .began, .ended, .skipped, .restored, .stopping: .normal
        case .replacing, .parallel, .queued, .routed: .trace
        }
    }

    func message(for execution: ExecutionInfo) -> String {
        func line(_ category: String, _ action: String) -> String {
            "[\(category)][\(execution.id.uuidString.prefix(8))] \(action) cycle=\(execution.name.debugDescription)"
        }

        switch self {
        case .began(let scope):
            return line(scope.category, "→ started" + scope.details)
        case .ended(let scope, let outcome, let duration):
            let result: String
            switch outcome {
            case .succeeded: result = scope == .startup ? "✓ ready" : "✓ completed"
            case .failed(let type): result = "✗ failed error=\(type)"
            case .cancelled: result = "• cancelled"
            case .releasedReadiness: result = "↗ released readiness"
            }
            return line(scope.category, result + scope.details + " elapsed=\(duration)")
        case .skipped(let name):
            return line("step", "⊘ skipped step=\(name.debugDescription)")
        case .restored:
            return line("execution", "↪ restored at suspension")
        case .stopping(let reason):
            return line("execution", "• stopping reason=\(reason)")
        case .replacing(let previous):
            return line("execution", "↻ replacing previous=\(previous.uuidString.prefix(8))")
        case .parallel(let count, let started):
            return line("parallel", (started ? "→ started" : "← joined") + " branches=\(count)")
        case .queued:
            return line("event", "⏳ queued")
        case .routed(let passes):
            return line("event", passes ? "↪ passed" : "✓ handled")
        }
    }
}

private extension Instrumentation.Scope {
    var category: String {
        switch self {
        case .startup: "startup"
        case .execution: "execution"
        case .step: "step"
        case .request: "request"
        case .awaiting: "awaiting"
        case .readinessBudget: "readinessBudget"
        case .teardown: "teardown"
        }
    }

    var details: String {
        switch self {
        case .step(let name, let priority): " step=\(name.debugDescription) priority=\(priority.rawValue)"
        case .request(let name): " request=\(name.debugDescription)"
        default: ""
        }
    }
}
