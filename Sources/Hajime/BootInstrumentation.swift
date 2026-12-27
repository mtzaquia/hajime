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

/// Configures low-overhead performance measurements for a ``Bootstrap`` or ``Plan``.
///
/// Hajime emits Instruments signposts by default in both debug and release
/// builds. Use ``measurements(_:)`` for completed intervals or ``intervals(_:)``
/// to start traces and receive their matching completions. In debug builds, ``Hajime/debug`` also
/// enables elapsed-time diagnostics. Use ``disabled`` to turn all timing paths off.
public struct BootInstrumentation: Sendable {
    /// One completed interval from a bootstrap, plan or resumable phase.
    public struct Measurement: Equatable, Sendable {
        /// The kind of work measured by an interval.
        public enum Scope: Equatable, Sendable {
            /// A start request through plan completion, failure or cancellation.
            case bootstrap

            /// A plan through completion of all its work, including a scoped plan or resumable phase.
            case plan

            /// The delay between a start request and execution of its plan.
            case scheduling

            /// Step execution after conditions pass, including the requested priority.
            case step(name: String, priority: TaskPriority)

            /// The operation closure passed to a step.
            case operation(step: String)

            /// A parallel group until all children finish or release readiness.
            case parallel

            /// The entire group, including time spent waiting for its budget.
            case background(steps: [String])

            /// The interval during which the group delays the next declaration.
            case readinessBudget(steps: [String])
        }

        /// How the measured work ended.
        public enum Outcome: Equatable, Sendable {
            /// The work completed successfully.
            case succeeded

            /// The work threw an error.
            ///
            /// `errorType` contains only the concrete type name. Hajime never
            /// includes an error description or associated values.
            case failed(errorType: String)

            /// The work ended with `CancellationError` or `CancellationReason`.
            case cancelled

            /// The interval ended because work stopped delaying readiness.
            ///
            /// The work itself remains active and later reports its own outcome.
            case releasedReadiness
        }

        /// The enclosing bootstrap, plan or resumable name. Unnamed plans use `"plan"`.
        public let bootstrap: String

        /// An opaque identifier shared by measurements from one execution.
        public let runID: UUID

        /// The one-based start number, or 1 for an independent plan run.
        public let attempt: UInt64
        /// Declared steps in order, including duplicates and skipped steps.
        public let stepNames: [String]

        /// The kind of work represented by this interval.
        public let scope: Scope

        /// The interval's start relative to the matching start request.
        public let startOffset: Duration

        /// The elapsed time before the interval completed.
        public let duration: Duration

        /// How the measured work ended.
        public let outcome: Outcome
    }

    /// Metadata available when a measured interval begins.
    public struct Interval: Sendable {
        /// The enclosing bootstrap, plan or resumable name. Unnamed plans use `"plan"`.
        public let bootstrap: String
        /// The identifier shared by all intervals in this attempt.
        public let runID: UUID
        /// The one-based start number, or 1 for an independent plan run.
        public let attempt: UInt64
        /// Declared steps in order, including duplicates and skipped steps.
        public let stepNames: [String]
        /// The work about to begin.
        public let scope: Measurement.Scope
        /// The start relative to the request, including scheduling delay.
        public let startOffset: Duration
    }

    /// Starts a trace per interval and calls its returned handler once at completion.
    ///
    /// Capture the trace in the returned closure to pair overlapping intervals
    /// even when their names match. Return `nil` for scopes you ignore. Both
    /// callbacks run synchronously on the reporting task and may overlap
    /// callbacks for other intervals. There is no main actor guarantee.
    /// Keep them short and thread-safe. Count `.step` starts per `runID`
    /// for executed occurrences. Skipped steps have no timing interval.
    public static func intervals(
        _ begin: @escaping @Sendable (Interval) -> (@Sendable (Measurement) -> Void)?
    ) -> BootInstrumentation {
        BootInstrumentation(emitsSignposts: true, handler: begin)
    }

    /// Emits execution intervals as Instruments signposts.
    public static let automatic = BootInstrumentation(
        emitsSignposts: true,
        handler: nil
    )

    /// Disables Instruments signposts, custom measurements, and timing diagnostics.
    public static let disabled = BootInstrumentation(
        emitsSignposts: false,
        handler: nil
    )

    let emitsSignposts: Bool
    typealias Handler = @Sendable (Interval) -> (@Sendable (Measurement) -> Void)?
    let handler: Handler?

    private init(
        emitsSignposts: Bool,
        handler: Handler?
    ) {
        self.emitsSignposts = emitsSignposts
        self.handler = handler
    }

    /// Emits Instruments signposts and forwards every completed interval.
    ///
    /// Hajime invokes `handler` synchronously on the task that completes the
    /// interval. The handler should record or enqueue the measurement in
    /// constant time. Blocking it delays the reporting task.
    /// Names are emitted as public diagnostic text, while callback values and
    /// error descriptions are never included.
    ///
    /// - Parameter handler: A thread-safe operation that accepts completed
    ///   intervals from any isolation context.
    /// - Returns: Instrumentation that emits signposts and measurements.
    public static func measurements(
        _ handler: @escaping @Sendable (Measurement) -> Void
    ) -> BootInstrumentation {
        intervals { _ in handler }
    }
}

final class BootRunInstrumentation: Sendable {
    private let rootSpan: BootSpan?
    private let schedulingSpan: BootSpan?

    init(
        bootstrap: String,
        attempt: UInt64,
        configuration: BootInstrumentation,
        requestedAt: ContinuousClock.Instant = .now,
        root: BootInstrumentation.Measurement.Scope = .bootstrap,
        stepNames: @autoclosure () -> [String]
    ) {
        let signposter = configuration.emitsSignposts
            ? OSSignposter(
                subsystem: "eu.lelfe.hajime",
                category: "Performance"
            )
            : .disabled
        #if DEBUG
        let diagnosticLevel = configuration.emitsSignposts || configuration.handler != nil
            ? Hajime.debug
            : .off
        #else
        let diagnosticLevel = Hajime.DebugLogLevel.off
        #endif

        guard signposter.isEnabled || configuration.handler != nil || diagnosticLevel != .off else {
            rootSpan = nil
            schedulingSpan = nil
            return
        }

        let descriptor = BootMeasurementDescriptor(
            bootstrap: bootstrap,
            runID: UUID(),
            attempt: attempt,
            stepNames: stepNames(),
            requestInstant: requestedAt,
            signposter: signposter,
            handler: configuration.handler,
            diagnosticLevel: diagnosticLevel
        )

        rootSpan = BootSpan(scope: root, descriptor: descriptor)
        schedulingSpan = root == .bootstrap ? BootSpan(scope: .scheduling, descriptor: descriptor) : nil
    }

    var traceID: String? {
        #if DEBUG
        rootSpan.map { String($0.descriptor.runID.uuidString.prefix(8)) }
        #else
        nil
        #endif
    }

    func measure<Result>(
        _ scope: BootInstrumentation.Measurement.Scope,
        operation: () async throws -> Result
    ) async rethrows -> Result {
        guard let span = start(scope) else {
            return try await operation()
        }

        do {
            let result = try await operation()
            span.finish(.succeeded)
            return result
        } catch {
            span.finish(.init(error))
            throw error
        }
    }

    func start(
        _ scope: BootInstrumentation.Measurement.Scope
    ) -> BootSpan? {
        guard let rootSpan else { return nil }
        let descriptor = rootSpan.descriptor
        guard descriptor.signposter.isEnabled || descriptor.handler != nil
            || descriptor.diagnosticLevel.includes(scope.timingLogLevel) else { return nil }
        return BootSpan(scope: scope, descriptor: descriptor)
    }

    func executionStarted() {
        schedulingSpan?.finish(.succeeded)
    }

    func finish(_ result: Result<Void, any Error>) {
        let outcome = BootInstrumentation.Measurement.Outcome(result)
        schedulingSpan?.finish(outcome)
        rootSpan?.finish(outcome)
    }
}

struct BootMeasurementDescriptor: Sendable {
    let bootstrap: String
    let runID: UUID
    let attempt: UInt64
    let stepNames: [String]
    let requestInstant: ContinuousClock.Instant
    let signposter: OSSignposter
    let handler: BootInstrumentation.Handler?
    let diagnosticLevel: Hajime.DebugLogLevel
}

final class BootSpan: Sendable {
    let descriptor: BootMeasurementDescriptor

    private enum State: Sendable {
        case active((@Sendable (BootInstrumentation.Measurement) -> Void)?)
        case finished
    }

    private let scope: BootInstrumentation.Measurement.Scope
    private let start: ContinuousClock.Instant
    private let intervalState: OSSignpostIntervalState?
    private let lock: OSAllocatedUnfairLock<State>

    init(
        scope: BootInstrumentation.Measurement.Scope,
        descriptor: BootMeasurementDescriptor
    ) {
        self.scope = scope
        self.descriptor = descriptor
        switch scope {
        case .bootstrap, .plan, .scheduling: start = descriptor.requestInstant
        default: start = .now
        }
        let completion = descriptor.handler?(.init(
            bootstrap: descriptor.bootstrap,
            runID: descriptor.runID,
            attempt: descriptor.attempt,
            stepNames: descriptor.stepNames,
            scope: scope,
            startOffset: descriptor.requestInstant.duration(to: start)
        ))

        lock = OSAllocatedUnfairLock(initialState: .active(completion))

        if descriptor.signposter.isEnabled {
            intervalState = descriptor.signposter.beginInterval(
                scope.signpostName,
                id: descriptor.signposter.makeSignpostID(),
                "bootstrap=\(descriptor.bootstrap, privacy: .public) run=\(descriptor.runID.uuidString, privacy: .public) attempt=\(descriptor.attempt) scope=\(scope.signpostDescription, privacy: .public)"
            )
        } else {
            intervalState = nil
        }
    }

    func finish(_ outcome: BootInstrumentation.Measurement.Outcome) {
        // Take the handler exactly once. A background task can retain this
        // span long after its trace has stopped.
        let previous = lock.withLock { state in
            defer { state = .finished }
            return state
        }
        guard case .active(let completion) = previous else { return }

        let end = ContinuousClock.now
        if let intervalState {
            descriptor.signposter.endInterval(
                scope.signpostName,
                intervalState,
                "outcome=\(outcome.signpostDescription, privacy: .public)"
            )
        }

        let measurement = BootInstrumentation.Measurement(
            bootstrap: descriptor.bootstrap,
            runID: descriptor.runID,
            attempt: descriptor.attempt,
            stepNames: descriptor.stepNames,
            scope: scope,
            startOffset: descriptor.requestInstant.duration(to: start),
            duration: start.duration(to: end),
            outcome: outcome
        )
        completion?(measurement)
        #if DEBUG
        if descriptor.diagnosticLevel.includes(scope.timingLogLevel) {
            hajimeLog.hajimeDebug(.timing(measurement))
        }
        #endif
    }
}

private extension BootInstrumentation.Measurement.Scope {
    var signpostName: StaticString {
        switch self {
        case .bootstrap: "Boot"
        case .plan: "Plan"
        case .scheduling: "Scheduling"
        case .step: "Step"
        case .operation: "Operation"
        case .parallel: "Parallel"
        case .background: "Background"
        case .readinessBudget: "Readiness Budget"
        }
    }

    var signpostDescription: String {
        switch self {
        case .bootstrap:
            "bootstrap"
        case .plan:
            "plan"
        case .scheduling:
            "scheduling"
        case let .step(name, priority):
            "step:\(name):\(priority.hajimeDescription)"
        case .operation(let step):
            "operation:\(step)"
        case .parallel:
            "parallel"
        case .background(let steps):
            "background:\(steps.joined(separator: ","))"
        case .readinessBudget(let steps):
            "readiness_budget:\(steps.joined(separator: ","))"
        }
    }
}

extension BootInstrumentation.Measurement.Outcome {
    init(_ error: any Error) {
        if error.isHajimeCancellation {
            self = .cancelled
        } else {
            self = .failed(errorType: hajimeErrorType(error))
        }
    }

    init(_ result: Result<Void, any Error>) {
        switch result {
        case .success:
            self = .succeeded
        case .failure(let error):
            self.init(error)
        }
    }

    var signpostDescription: String {
        switch self {
        case .succeeded:
            "succeeded"
        case .failed(let errorType):
            "failed:\(errorType)"
        case .cancelled:
            "cancelled"
        case .releasedReadiness:
            "released_readiness"
        }
    }
}
