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

/// Correlate an execution with its parent without exposing a business identity.
public struct ExecutionInfo: Sendable, Equatable, Identifiable {
    /// Identifies one execution. A replacement gets a new ID.
    public let id: UUID
    /// The direct parent's execution ID, or `nil` for a root.
    public let parentID: UUID?
    /// The definition's ``Cycle/name`` at registration. Distinct executions can share a name.
    public let name: String
    private let definitionType: ObjectIdentifier

    init<C: Cycle>(_ definition: C, parentID: UUID?, id: UUID = UUID()) {
        self.id = id
        self.parentID = parentID
        name = definition.name
        definitionType = ObjectIdentifier(C.self)
    }

    /// Matches the exact definition type registered for this execution.
    ///
    /// Use `measurement.execution.is(Session.self)` across replacements.
    /// Compare ``id`` with `session.info.id` for a single execution.
    public func `is`<C: Cycle>(_ type: C.Type) -> Bool {
        definitionType == ObjectIdentifier(type)
    }
}

/// Synchronous timing hooks may overlap. Keep them short and thread-safe.
public struct Instrumentation: Sendable {
    /// Work measured between the beginning and end of one interval.
    public enum Scope: Sendable, Equatable {
        case startup, execution
        case step(name: String, priority: TaskPriority)
        case request(name: String)
        case awaiting, readinessBudget, teardown

        fileprivate var label: StaticString {
            switch self {
            case .startup: "Startup"
            case .execution: "Execution"
            case .step: "Step"
            case .request: "Request"
            case .awaiting: "Awaiting"
            case .readinessBudget: "Readiness Budget"
            case .teardown: "Teardown"
            }
        }
    }

    /// Metadata for a live interval. The offset uses this execution's registration as origin.
    public struct Interval: Sendable, Equatable {
        public let execution: ExecutionInfo
        public let scope: Scope
        public let startOffset: Duration
    }

    /// The duration and classification of a completed interval. Failure payloads are excluded.
    public struct Measurement: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable {
            case succeeded
            case failed(errorType: String)
            case cancelled, releasedReadiness

            init(_ error: (any Error)?) {
                if let error {
                    self =
                        CancellationReason.isCancellation(error)
                        ? .cancelled : .failed(errorType: String(reflecting: type(of: error)))
                } else {
                    self = .succeeded
                }
            }
        }
        public let interval: Interval
        public var execution: ExecutionInfo { interval.execution }
        public var scope: Scope { interval.scope }
        public let duration: Duration
        public let outcome: Outcome
    }

    typealias Completion = @Sendable (Measurement) -> Void
    fileprivate let enabled: Bool
    fileprivate let handler: (@Sendable (Interval) -> Completion?)?

    /// Emit Instruments signposts without a custom callback.
    public static let automatic = Self(enabled: true, handler: nil)
    /// Disable signposts and custom timing for the inheriting subtree.
    public static let disabled = Self(enabled: false, handler: nil)

    /// The returned closure is paired with this interval, including cancellation.
    public static func intervals(
        _ begin: @escaping @Sendable (Interval) -> (@Sendable (Measurement) -> Void)?
    ) -> Self { Self(enabled: true, handler: begin) }

    /// Record completed intervals synchronously on the reporting task.
    public static func measurements(_ receive: @escaping @Sendable (Measurement) -> Void) -> Self {
        intervals { _ in receive }
    }
}

let logger = Logger(subsystem: "eu.lelfe.hajime", category: "lifecycle")
private let signposter = OSSignposter(logger: logger)

struct Timing: Sendable {
    let info: ExecutionInfo
    let configuration: Instrumentation
    private let origin = ContinuousClock.now

    func begin(_ scope: Instrumentation.Scope) -> Span? {
        let signposting = configuration.enabled && signposter.isEnabled
        #if DEBUG
        let logging = Hajime.debug != .off
        #else
        let logging = false
        #endif
        guard signposting || configuration.handler != nil || logging else { return nil }
        info.log(.began(scope))
        let interval = Instrumentation.Interval(
            execution: info, scope: scope, startOffset: origin.duration(to: .now))
        let completion = ExecutionOwner.observing { configuration.handler?(interval) }
        let signpost =
            signposting
            ? signposter.beginInterval(
                scope.label, id: signposter.makeSignpostID(),
                "\(info.name, privacy: .public) \(info.id.uuidString, privacy: .public) \(String(describing: scope), privacy: .public)"
            ) : nil
        return Span(interval: interval, completion: completion, signpost: signpost)
    }
}

// One owning scope ends each span once. Never retain the completion on the handle.
struct Span: Sendable {
    let interval: Instrumentation.Interval
    let completion: Instrumentation.Completion?
    let signpost: OSSignpostIntervalState?
    let start = ContinuousClock.now

    func finish(_ outcome: Instrumentation.Measurement.Outcome) {
        let duration = start.duration(to: .now)
        if let signpost { signposter.endInterval(interval.scope.label, signpost) }
        interval.execution.log(.ended(interval.scope, outcome, duration))
        ExecutionOwner.observing { completion?(.init(interval: interval, duration: duration, outcome: outcome)) }
    }
}
