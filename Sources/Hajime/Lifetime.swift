/// The original application error and its safe diagnostic label.
public struct Failure: Sendable {
    public let error: any Error
    public var errorType: String { String(reflecting: type(of: error)) }
    init(_ error: any Error) { self.error = error }
}

/// Only the cancelled caller sees `.reader`. It leaves the execution alive.
public enum CancellationReason: Error, Sendable, Equatable {
    case explicit, replaced, parentStopped, reader

    public static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || error is Self
    }
}

/// A bounded wait expired.
public struct Timeout: Error, Sendable {}

/// This operation would have to wait for itself.
public struct DependencyCycle: Error, Sendable {}

/// The reason for cleanup. Available before cleanup completes.
public enum Outcome: Sendable {
    case finished
    case failed(Failure)
    case cancelled(CancellationReason)
}

/// A resident stays ready until stopped or replaced.
public enum ResidentState: Sendable {
    case initializing, ready
    case stopping(Outcome)
    case failed(Failure)
    case cancelled(CancellationReason)
}

/// Only an explicit suspension point produces `.awaiting`.
public enum EphemeralState: Sendable {
    case running, awaiting
    case stopping(Outcome)
    case finished
    case failed(Failure)
    case cancelled(CancellationReason)
}

/// A sendable definition. Each execution owns its own state.
public protocol Cycle: Sendable {
    associatedtype State: Sendable
    associatedtype Body: Sendable
    @Builder<Self, Body> var steps: Body { get }
    /// Runs once after descendants and work return, before terminal publication.
    func onStop(_ outcome: Outcome) async
}

extension Cycle {
    public func onStop(_ outcome: Outcome) async {}
}

/// Long-lived work whose required startup establishes readiness.
public protocol Resident: Cycle where State == ResidentState, Body == StartupBody<Self> {}

extension Resident {
    public typealias Startup = StartupBody<Self>
    public var steps: Startup { Startup(nodes: []) }
}

/// Finite work ending in the result of its last step.
public protocol Ephemeral: Cycle where State == EphemeralState, Body: StepList {}

extension Ephemeral {
    public typealias Steps<T: Sendable, each Answer: Sendable> = StepsBody<Self, T, repeat each Answer>
}

/// A single implicit identity per definition type and direct parent.
public struct ByType: Hashable, Sendable {
    fileprivate init() {}
}

/// Opt into replacement. If supplied, `id` must stay stable for the entire
/// execution, including cleanup. This applies to reference types too.
public protocol Swappable: Cycle, Identifiable where ID: Sendable {}

extension Swappable {
    public var id: ByType { ByType() }
}

/// One execution of a definition. A new spawn always creates a new execution.
@MainActor public final class Hajime<Definition: Cycle> {
    public nonisolated let definition: Definition

    init(_ definition: Definition) {
        self.definition = definition
    }
}
