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

import Hajime
import Testing

struct ExpectedError {
    let matches: (ExecutionError<any Error>) -> Bool

    static func cancelled(_ reason: CancellationReason) -> Self {
        Self { if case .cancelled(reason) = $0 { true } else { false } }
    }

    static var dependencyCycle: Self {
        Self { if case .dependencyCycle = $0 { true } else { false } }
    }

    static func failed<E: Error>(_ type: E.Type) -> Self {
        Self {
            guard case .failed(let error) = $0 else { return false }
            return error is E
        }
    }

    static func failed<E: Error & Equatable>(_ value: E) -> Self {
        Self {
            guard case .failed(let error) = $0 else { return false }
            return error as? E == value
        }
    }
}

nonisolated(nonsending) func expectExecutionError<T>(
    _ expected: ExpectedError,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ body: () async throws -> T
) async {
    do {
        _ = try await body()
        Issue.record("Expected an execution error", sourceLocation: sourceLocation)
    } catch {
        guard let error = error as? ExecutionError<any Error>, expected.matches(error) else {
            Issue.record("Unexpected error: \(error)", sourceLocation: sourceLocation)
            return
        }
    }
}
