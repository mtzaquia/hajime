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

/// The original application error and its safe diagnostic label.
public struct Failure: Sendable {
    /// The original domain failure. Treat the payload as private application data.
    public let error: any Error
    /// The reflected type name used in diagnostics.
    public var errorType: String { String(reflecting: type(of: error)) }
    init(_ error: any Error) { self.error = error }
}

/// Cancelling a caller leaves the execution alive. A request withdrawn by
/// its caller reports `.reader` to both the caller and the request cleanup.
public enum CancellationReason: Error, Sendable, Equatable {
    /// Owner stop, replacement, parent shutdown, or cancellation of an individual reader.
    case explicit, replaced, parentStopped, reader

    /// Recognize Swift cancellation and all Hajime cancellation causes.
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

    init(failure error: any Error) {
        if let reason = error as? CancellationReason {
            self = .cancelled(reason)
        } else if error is CancellationError {
            self = .cancelled(.explicit)
        } else {
            self = .failed(Failure(error))
        }
    }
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
    /// The display name for logs, signposts and instrumentation. Defaults to the type name.
    ///
    /// Hajime reads this once at registration. Choose a short, stable label from a
    /// fixed set. Labels are public. Omit identifiers, payloads and personal data.
    /// Changing the label has no effect on lookup or replacement.
    var name: String { get }
    /// Synchronous routing decisions installed before startup.
    var events: Events { get }
    /// Capabilities available to this execution and its descendants.
    var requests: Requests { get }
    associatedtype State: Sendable
    associatedtype Body: Sendable
    /// Hajime reads this property on the main actor when registering the execution.
    /// A builder `if` chooses declarations before their steps run. Use `.when` to
    /// read state changed by earlier steps. Each operation keeps its own isolation.
    @MainActor @Builder<Self, Body> var steps: Body { get }
    /// Runs once after descendants and work return, before terminal publication.
    func onStop(_ outcome: Outcome) async
}

extension Cycle {
    public typealias Events = EventHandlers<Self>
    public typealias Requests = RequestHandlers<Self>
    /// A helper returns `Steps<Output>`. Only an ephemeral's own `steps`
    /// declaration can add an event type for ``Awaiting``.
    public typealias Steps<T: Sendable, each Event: Sendable> = StepsBody<Self, T, repeat each Event>
    /// Extract steps into a computed property or function on a cycle.
    ///
    /// Hajime inserts the declarations inline. Inside ``Parallel``, each
    /// top-level step becomes a separate branch. Keep ``Background`` and
    /// ``Awaiting`` in the enclosing lifecycle. Annotate helpers that read
    /// main-actor state with `@MainActor`.
    public typealias StepBuilder = Builder<Self, Steps<Void>>

    public var name: String { String(describing: Self.self) }
    public var events: Events { .init() }
    public var requests: Requests { .init() }
    public func onStop(_ outcome: Outcome) async {}
}

/// Long-lived work whose required startup establishes readiness.
public protocol Resident: Cycle where State == ResidentState, Body == StartupBody<Self> {}

extension Resident {
    public typealias Startup = StartupBody<Self>
    @MainActor public var steps: Startup { Startup(nodes: []) }
}

/// Finite work ending in the result of its last step.
public protocol Ephemeral: Cycle where State == EphemeralState, Body: StepList {}

/// A single implicit identity per definition type and direct parent.
public struct ByType: Hashable, Sendable {
    init() {}
}

/// Opt into replacement. If supplied, `id` must stay stable for the entire
/// execution, including cleanup. This applies to reference types too.
public protocol Swappable: Cycle, Identifiable where ID: Sendable {}

extension Swappable {
    /// All definitions of this type share a single identity under each parent.
    public var id: ByType { ByType() }
}
