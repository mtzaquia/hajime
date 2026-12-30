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

/// Where a split ephemeral begins when restoring application-owned state.
public enum StartPosition: Sendable {
    /// Skip preparation and wait for an event at the final ``Awaiting``.
    case awaiting
}

struct Interceptor: Sendable {
    typealias Build = @MainActor @Sendable () -> [Instruction]
    let type: ObjectIdentifier
    let match: @MainActor @Sendable (any Sendable) -> Build?
}

/// The matcher also consumes duplicates while the continuation is running.
@MainActor struct Suspension {
    let interceptor: Interceptor
    let answers = AnswerChannel<Interceptor.Build>()
}

extension Execution where Definition: Ephemeral, Definition.Body == Definition.Body.SplitBody {
    /// Whether this execution's ``Awaiting`` has accepted its first matching answer.
    ///
    /// This observable property becomes true synchronously at acceptance, even
    /// during preparation. It stays true through failure, cancellation and cleanup.
    /// Stopping without an answer leaves it false. A queued event can match later.
    /// Await ``value`` for the final result.
    public var hasAcceptedAnswer: Bool { node.hasAcceptedAnswer }
}
