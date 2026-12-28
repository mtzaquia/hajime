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

extension Hajime {
    /// A readiness wait reached its deadline. The cycle continues running.
    public struct Timeout: Error, Sendable {}

    /// How to handle a matching plan or ephemeral within the same owner.
    public enum Policy: Sendable {
        /// Run separately. Independent operations never participate in matching.
        case independent
        /// Cancel the matching attempt and wait for its work before starting the new one.
        case replace
        /// Return the matching pending attempt, leaving the unused candidate untouched.
        case reuse
    }

    /// The builder context that permits background groups during initialization.
    public enum Startup {}

    /// Identifies a shared resident by name under its direct parent.
    public struct Resident: Sendable {
        /// How to establish a named resident under one parent.
        public enum Policy: Sendable {
            /// Return the active child, keeping its startup and handlers.
            case reuse
            /// Cancel the previous child and join its work before starting the next.
            case replace
        }

        let name: String

        /// Declare a dependency such as `static let session = Self("session")`
        /// in an extension of `Hajime.Resident`. Equal names select the same dependency.
        public init(_ name: String) { self.name = name }

        /// Spell a shared dependency inline, as in `app.spawn(.resident("session"))`.
        public static func resident(_ name: String) -> Self { Self(name) }
    }

    /// The observable state of a single lifetime.
    public enum State: Sendable, Equatable {
        /// Initialization or a predecessor's cleanup is still running.
        case initializing
        /// Startup succeeded. Background work can still be running.
        case ready
        /// An ephemeral accepted its callback and reserved its outcome.
        case finishing
        /// Successful completion. The onStop closure receives this outcome
        /// before cleanup. Observers see it once cleanup has returned.
        case finished
        /// Required startup or completion failed.
        case failed(Failure)
        /// Cancellation was requested. Await stop to join cleanup.
        case cancelled(CancellationReason)

        var acceptsCompletion: Bool { self == .initializing || self == .ready }

        /// Whether the outcome is fixed, including cancellation during cleanup.
        public var isTerminal: Bool {
            switch self {
            case .initializing, .ready, .finishing: false
            case .finished, .failed, .cancelled: true
            }
        }

        /// Compares phases and cancellation causes independently of failure payloads.
        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.initializing, .initializing), (.ready, .ready), (.finishing, .finishing),
                 (.finished, .finished), (.failed, .failed): true
            case let (.cancelled(a), .cancelled(b)): a == b
            default: false
            }
        }
    }

    /// A synchronous routing decision with optional work owned by this cycle.
    public struct Response<Completion> {
        enum Action {
            case pass(Plan?)
            case handled(Plan?)
            case finish(Completion)
        }
        let action: Action

        /// Continue immediately to the next recipient.
        public static var pass: Self { Self(action: .pass(nil)) }

        /// Consume the event immediately.
        public static var handled: Self { Self(action: .handled(nil)) }

        /// Run a plan before continuing this event's delivery, even on plan failure.
        public static func pass(@PlanBuilder<Plan> _ body: () -> PlanBuilder<Plan>) -> Self {
            Self(action: .pass(Plan(nil, body)))
        }

        /// Consume the event and schedule a plan. Other events remain deliverable.
        public static func handled(@PlanBuilder<Plan> _ body: () -> PlanBuilder<Plan>) -> Self {
            Self(action: .handled(Plan(nil, body)))
        }

        /// Reserve one completion. The operation runs after successful startup,
        /// preserving its declared isolation just like a direct `finish` call.
        public static func finish<Output: Sendable>(
            _ action: @isolated(any) @escaping @Sendable () async throws -> Output
        ) -> Self where Completion == @MainActor () async throws -> Output {
            // Keep the isolated function out of generic metadata on iOS 17
            // and macOS 14. The wrapper forwards to the operation's actor.
            Self(action: .finish { try await action() })
        }
    }

    /// The response of an ephemeral producing an output after startup.
    public typealias Reply<Output> = Response<@MainActor () async throws -> Output>
}
