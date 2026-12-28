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

extension Hajime {
    /// A cycle’s typed handlers, assembled before startup.
    ///
    /// Chain one `.on` per event type. Handlers run on the main actor.
    /// The enclosing cycle determines whether they can finish a pending result.
    ///
    /// ```swift
    /// let app = Hajime.start("app", events: {
    ///     .on(URL.self) { url in .handled { navigate(to: url) } }
    ///     .on(analytics.sceneChanged)
    /// })
    /// ```
    @MainActor
    public struct Events<Completion> {
        typealias Handler = @MainActor (any Sendable) -> Response<Completion>
        private(set) var handlers: [ObjectIdentifier: Handler] = [:]

        /// Registers the first handler for a specific event type.
        public static func on<Event: Sendable>(
            _ type: Event.Type, _ handler: @escaping @MainActor (Event) -> Response<Completion>
        ) -> Self {
            Self().on(type, handler)
        }

        /// Infers the first event type from a typed closure or method reference.
        public static func on<Event: Sendable>(
            _ handler: @escaping @MainActor (Event) -> Response<Completion>
        ) -> Self {
            on(Event.self, handler)
        }

        /// Returns the registrations extended with a handler for another event type.
        ///
        /// - Precondition: Each event type can appear only once in a registration chain.
        public func on<Event: Sendable>(
            _ type: Event.Type, _ handler: @escaping @MainActor (Event) -> Response<Completion>
        ) -> Self {
            let key = ObjectIdentifier(type)
            precondition(handlers[key] == nil, "Duplicate Hajime handler for \(type)")
            var copy = self
            copy.handlers[key] = { event in
                guard let value = event as? Event else { return .pass }
                return handler(value)
            }
            return copy
        }

        /// Infers the additional event type from a typed closure or method reference.
        ///
        /// - Precondition: Each event type can appear only once in a registration chain.
        public func on<Event: Sendable>(
            _ handler: @escaping @MainActor (Event) -> Response<Completion>
        ) -> Self {
            on(Event.self, handler)
        }
    }
}
