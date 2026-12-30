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

    func offer(_ event: any Sendable) -> Bool {
        guard let build = interceptor.match(event) else { return false }
        answers.reserve(.success(build))
        return true
    }
}
