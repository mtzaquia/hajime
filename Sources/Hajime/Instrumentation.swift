import Foundation
import os

/// Correlate an execution with its parent without exposing a business identity.
public struct ExecutionInfo: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let parentID: UUID?
    public let name: String
}

/// Synchronous timing hooks may overlap. Keep them short and thread-safe.
public struct Instrumentation: Sendable {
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

    public struct Interval: Sendable, Equatable {
        public let execution: ExecutionInfo
        public let scope: Scope
        public let startOffset: Duration
    }

    public struct Measurement: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable {
            case succeeded, failed(errorType: String), cancelled, releasedReadiness

            init(_ error: (any Error)?) {
                if let error {
                    self = CancellationReason.isCancellation(error)
                        ? .cancelled : .failed(errorType: String(reflecting: type(of: error)))
                } else { self = .succeeded }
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
    public static let disabled = Self(enabled: false, handler: nil)

    /// The returned closure is paired with this interval, including cancellation.
    public static func intervals(
        _ begin: @escaping @Sendable (Interval) -> (@Sendable (Measurement) -> Void)?
    ) -> Self { Self(enabled: true, handler: begin) }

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
        guard configuration.enabled, signposter.isEnabled || configuration.handler != nil else { return nil }
        let interval = Instrumentation.Interval(execution: info, scope: scope, startOffset: origin.duration(to: .now))
        let completion = ExecutionOwner.observing { configuration.handler?(interval) }
        let signpost = signposter.isEnabled ? signposter.beginInterval(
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
        ExecutionOwner.observing { completion?(.init(interval: interval, duration: duration, outcome: outcome)) }
    }
}
