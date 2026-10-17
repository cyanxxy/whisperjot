// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation

/// The real socket.
///
/// The credential goes in the `x-goog-api-key` HEADER, never `?key=`. Every
/// published example for this endpoint uses the query form, and it does work —
/// but a TLS-terminating proxy logs the request line, query string included, so
/// `?key=` writes the user's long-lived API key into whatever keeps those logs.
/// The header form was verified against the live service by
/// `LiveWebSocketAuthProbeTests`: both arms return `setupComplete`, so there is
/// no reason to accept the worse one. This matches `GeminiClient`'s rule for
/// every other call the app makes.
public final class WebSocketTransport: LiveTransport, @unchecked Sendable {

    public static let endpoint =
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

    /// Built at connect time, so the key is read off the main actor and only
    /// when a session actually opens.
    private let makeRequest: @Sendable () -> URLRequest
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    /// Final. A transport is one socket for one dictation: once closed, its
    /// session is invalidated and a late `connect` must not open anything.
    private var closed = false
    private let lock = NSLock()

    /// Gemini's Live API: the key in a header, never in the query string.
    public convenience init(apiKey: @escaping @Sendable () -> String) {
        self.init(request: {
            var request = URLRequest(url: URL(string: Self.endpoint)!)
            request.setValue(apiKey(), forHTTPHeaderField: "x-goog-api-key")
            return request
        })
    }

    /// Any other service: its URL and its auth headers, as the dialect needs.
    public init(request: @escaping @Sendable () -> URLRequest) {
        self.makeRequest = request
        let config = URLSessionConfiguration.ephemeral
        // Fail fast rather than parking. `waitsForConnectivity` would leave an
        // offline dictation holding an unresolved connection for its whole
        // duration while the ring quietly fills and drops — the batch fallback
        // can only run once this admits defeat. Matches GeminiClient.
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config)
    }

    /// Creates and resumes the task under the same lock `close` takes, so a
    /// close that lands first wins outright. Otherwise an abort racing the
    /// handshake could find no task to cancel, and the socket created a moment
    /// later would stay open with nobody left to close it — and creating a task
    /// on an invalidated session is an exception, not an error.
    public func connect() async throws {
        let request = makeRequest()
        try lock.withLock {
            guard !closed else { throw URLError(.cancelled) }
            let task = session.webSocketTask(with: request)
            self.task = task
            task.resume()
        }
    }

    public func send(_ data: Data) async throws {
        let task = lock.withLock { self.task }
        guard let task else { throw LiveError.setupTimedOut }
        try await task.send(.data(data))
    }

    public func sendText(_ text: String) async throws {
        let task = lock.withLock { self.task }
        guard let task else { throw LiveError.setupTimedOut }
        try await task.send(.string(text))
    }

    public func receive() async throws -> Data {
        let task = lock.withLock { self.task }
        guard let task else { throw LiveError.setupTimedOut }
        switch try await task.receive() {
        case .data(let data):
            return data
        case .string(let text):
            return Data(text.utf8)
        @unknown default:
            return Data()
        }
    }

    /// Idempotent. Also invalidates the session: a URLSession lives until it is
    /// invalidated, so one per dictation that is never let go is a leak per
    /// dictation. The socket has just been cancelled, so letting outstanding
    /// tasks finish costs nothing and keeps the goingAway close frame intact.
    public func close() {
        lock.lock()
        let task = self.task
        self.task = nil
        let first = !closed
        closed = true
        lock.unlock()
        task?.cancel(with: .goingAway, reason: nil)
        if first { session.finishTasksAndInvalidate() }
    }
}
