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

/// Groups plans and resumables with the same application failure type.
///
/// Use `Failable<PaymentError>.Plan` or declare `typealias Payment = Failable<PaymentError>`
/// to share that contract across a feature. Use `Never` for work with no domain failures.
public enum Failable<Failure: Error> {}

/// The outcome thrown by a plan, readiness wait, scoped run or resumable reader.
public enum ExecutionError<Failure: Error>: Error {
    /// An operation or external callback failed.
    case failed(Failure)
    /// The caller stopped waiting or the operation ended early.
    case cancelled(CancellationReason)
    /// Work attempted to wait for its own completion.
    case dependencyCycle

    /// Whether this outcome represents cancellation, regardless of its cause.
    public var isCancellation: Bool {
        if case .cancelled = self { return true }
        return false
    }
}

extension ExecutionError: Equatable where Failure: Equatable {}

extension Hajime {
    /// Returns the application error carried by ``ExecutionError/failed(_:)``.
    ///
    /// Use this when forwarding a caught error to an existing application
    /// handler. It removes one failure wrapper, even after type erasure.
    /// Cancellation, dependency cycles and other errors pass through unchanged.
    public static func unwrap(_ error: any Error) -> any Error {
        guard let issue = error as? any ExecutionIssue, case .failed(let failure) = issue.erased else {
            return error
        }
        return failure
    }

    /// Recognizes Swift cancellation and any specialization of ``ExecutionError/cancelled(_:)``.
    ///
    /// Use this when a surrounding `do` block or task has erased the error type.
    public static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? any ExecutionIssue)?.isCancellation == true
    }
}

// Task groups and instrumentation use untyped throws. Keep the application
// error visible to diagnostics across nested execution boundaries.
private protocol ExecutionIssue: Error {
    var isCancellation: Bool { get }
    var erased: ExecutionError<any Error> { get }
}

extension ExecutionError: ExecutionIssue {
    fileprivate var erased: ExecutionError<any Error> {
        switch self {
        case .failed(let error): .failed(error)
        case .cancelled(let reason): .cancelled(reason)
        case .dependencyCycle: .dependencyCycle
        }
    }

    init(catching error: any Error) {
        if error is CancellationError {
            self = .cancelled(.explicit)
            return
        }
        if let issue = error as? any ExecutionIssue {
            switch issue.erased {
            case .cancelled(let reason):
                self = .cancelled(reason)
                return
            case .dependencyCycle:
                self = .dependencyCycle
                return
            case .failed(let underlying):
                if let failure = underlying as? Failure {
                    self = .failed(failure)
                    return
                }
            }
        }
        // The builder admits only Failure and Never, including for nested
        // declarations. This also covers a domain that is itself an ExecutionError.
        guard let failure = error as? Failure else {
            preconditionFailure("An operation violated its declared failure type")
        }
        self = .failed(failure)
    }
}

extension Error {
    var isHajimeCancellation: Bool { Hajime.isCancellation(self) }

    var isDependencyCycle: Bool {
        if case .dependencyCycle = (self as? any ExecutionIssue)?.erased { return true }
        return false
    }
}
