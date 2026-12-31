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

/// Apple URLSessionWebSocketTask and URLSessionTaskDelegate, 2026-12-30.
/// A redirect happens before the upgrade. Compare every hop with the
/// original destination before forwarding the credential.
final class GeminiLiveRedirects: NSObject, URLSessionTaskDelegate {
    let isAuthorized: @Sendable () -> Bool

    init(isAuthorized: @escaping @Sendable () -> Bool) {
        self.isAuthorized = isAuthorized
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard isAuthorized(), let original = task.originalRequest,
              let source = original.url, let destination = request.url,
              source.scheme?.lowercased() == "wss", destination.scheme?.lowercased() == "wss",
              let host = source.host?.lowercased(), host == destination.host?.lowercased(),
              (source.port ?? 443) == (destination.port ?? 443),
              destination.user == nil, destination.password == nil,
              let key = original.value(forHTTPHeaderField: "x-goog-api-key"), !key.isEmpty
        else { return nil }
        var redirect = request
        redirect.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return redirect
    }
}

/// The real socket.
///
/// The credential goes in the `x-goog-api-key` HEADER, never `?key=`. Every
/// published example for this endpoint uses the query form, and it does work —
/// but a TLS-terminating proxy logs the request line, query string included, so
/// `?key=` writes the user's long-lived API key into whatever keeps those logs.
/// The header form was verified against the live service — the handshake
/// answers `setupComplete` either way — so there is no reason to accept the
/// worse one. This matches `GeminiClient`'s rule for every other call the app
/// makes.
public final class WebSocketTransport: LiveTransport, @unchecked Sendable {

    // Gemini Live WebSocket reference, 2026-12-30. Keep a gateway's
    // path prefix and port, just as the batch client does.
    static func liveURL(endpoint: URL) -> URL? {
        let path = "ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        guard var parts = URLComponents(url: endpoint.appendingPathComponent(path), resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host != nil else { return nil }
        parts.scheme = "wss"
        return parts.url
    }

    /// Built at connect time, so the key is read off the main actor and only
    /// when a session actually opens.
    private let makeRequest: @Sendable () throws -> URLRequest
    private let session: URLSession
    private let authorized: @Sendable () -> Bool
    private var task: URLSessionWebSocketTask?
    /// Final. A transport is one socket for one dictation: once closed, its
    /// session is invalidated and a late `connect` must not open anything.
    private var closed = false
    private let lock = NSLock()

    /// Gemini's Live API: the key in a header, never in the query string.
    public convenience init(endpoint: URL = GeminiConfig().endpoint,
                            apiKey: @escaping @Sendable () -> String,
                            isAuthorized: @escaping @Sendable () -> Bool = { true }) {
        self.init(request: {
            guard let url = Self.liveURL(endpoint: endpoint) else { throw URLError(.badURL) }
            guard let key = APIKeyText.headerValue(apiKey()) else { throw TranscriptionError.auth }
            var request = URLRequest(url: url)
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            return request
        }, isAuthorized: isAuthorized, redirects: GeminiLiveRedirects(isAuthorized: isAuthorized))
    }

    /// Any other service: its URL and its auth headers, as the dialect needs.
    public convenience init(request: @escaping @Sendable () throws -> URLRequest,
                            isAuthorized: @escaping @Sendable () -> Bool = { true }) {
        // URLSessionWebSocketTask uses the task delegate for redirects
        // during upgrade (Apple, 2026-12-31). A fixed endpoint has no
        // alternate destination, even if a redirect drops the key.
        self.init(request: request, isAuthorized: isAuthorized, redirects: RefuseUploadRedirects())
    }

    private init(request: @escaping @Sendable () throws -> URLRequest,
                 isAuthorized: @escaping @Sendable () -> Bool, redirects: any URLSessionTaskDelegate) {
        self.makeRequest = request
        self.authorized = isAuthorized
        let config = URLSessionConfiguration.ephemeral
        // Fail fast rather than parking. `waitsForConnectivity` would leave an
        // offline dictation holding an unresolved connection for its whole
        // duration while the ring quietly fills and drops — the batch fallback
        // can only run once this admits defeat. Matches GeminiClient.
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config, delegate: redirects, delegateQueue: nil)
    }

    /// The credential version and endpoint are cheap to check on every
    /// frame. Only connect reads the key itself.
    public var isAuthorized: Bool { authorized() }

    private func requireAuthorization() throws {
        guard isAuthorized else {
            close()
            throw TranscriptionError.auth
        }
    }

    /// Creates and resumes the task under the same lock `close` takes, so a
    /// close that lands first wins outright. Otherwise an abort racing the
    /// handshake could find no task to cancel, and the socket created a moment
    /// later would stay open with nobody left to close it — and creating a task
    /// on an invalidated session is an exception, not an error.
    public func connect() async throws {
        try requireAuthorization()
        let request = try makeRequest()
        try requireAuthorization()
        try lock.withLock {
            guard !closed else { throw URLError(.cancelled) }
            let task = session.webSocketTask(with: request)
            self.task = task
            task.resume()
        }
    }

    private func activeTask() throws -> URLSessionWebSocketTask {
        try requireAuthorization()
        let task = lock.withLock { self.task }
        guard let task else { throw LiveError.setupTimedOut }
        return task
    }

    public func send(_ data: Data) async throws {
        try await activeTask().send(.data(data))
    }

    public func sendText(_ text: String) async throws {
        try await activeTask().send(.string(text))
    }

    public func receive() async throws -> Data {
        let task = try activeTask()
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await task.receive()
        } catch {
            // URLSessionWebSocketTask.closeCode and Gemini API errors,
            // 2026-12-25. Never log the server's free-form close reason.
            guard task.closeCode != .invalid else { throw error }
            throw LiveError.socketClosed(task.closeCode.rawValue)
        }
        try requireAuthorization()
        switch message {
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
