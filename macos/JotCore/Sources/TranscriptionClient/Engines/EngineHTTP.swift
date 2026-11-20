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

/// The audio an engine uploads, encoded from the capture CAF on demand.
public enum AudioUpload {
    /// FLAC, in memory. The file FLACEncoder writes is derived data and is
    /// removed straight away, as on the Gemini path: the CAF is the only audio
    /// artifact that persists.
    public static func flac(from cafURL: URL) throws -> Data {
        let flacURL = cafURL.deletingLastPathComponent().appendingPathComponent("audio.engine.flac")
        let encoded = try FLACEncoder.encode(cafURL: cafURL, flacURL: flacURL)
        defer { try? FileManager.default.removeItem(at: encoded.url) }
        return try Data(contentsOf: encoded.url)
    }
}

/// A multipart/form-data body, built in field order — some APIs (xAI) ignore
/// fields that follow the file.
public struct Multipart: Sendable {
    public let boundary = "jot-\(UUID().uuidString)"
    private(set) var body = Data()

    public init() {}

    public var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    public mutating func field(_ name: String, _ value: String, contentType: String? = nil) {
        line("--\(boundary)")
        line("Content-Disposition: form-data; name=\"\(name)\"")
        if let contentType { line("Content-Type: \(contentType)") }
        line("")
        line(value)
    }

    public mutating func file(_ name: String, filename: String, contentType: String, data: Data) {
        line("--\(boundary)")
        line("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"")
        line("Content-Type: \(contentType)")
        line("")
        body.append(data)
        line("")
    }

    /// The finished body, closing boundary included.
    public func finished() -> Data {
        var out = body
        out.append(Data("--\(boundary)--\r\n".utf8))
        return out
    }

    private mutating func line(_ text: String) {
        body.append(Data((text + "\r\n").utf8))
    }

    /// The human-readable message from the error bodies these APIs send:
    /// `{"error": {"message"}}`, `{"error": "…"}`, `{"message"}` or
    /// `{"detail": {"message"}}` / `{"detail": "…"}`.
    static func errorMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for key in ["error", "detail"] {
            if let nested = root[key] as? [String: Any], let message = nested["message"] as? String { return message }
            if let message = root[key] as? String { return message }
        }
        return root["message"] as? String
    }
}

/// The transport every engine shares: one ephemeral session, the overall
/// deadline, URLError → failure-matrix mapping. What differs per service —
/// the URL, the auth headers, the body, the status mapping — is passed in.
public final class EngineHTTP: Sendable {
    private let session: URLSession
    private let auth: @Sendable () -> [String: String]

    public convenience init(auth: @escaping @Sendable () -> [String: String]) {
        self.init(auth: auth, protocolClasses: nil)
    }

    /// `protocolClasses` lets a test answer the requests itself.
    init(auth: @escaping @Sendable () -> [String: String], protocolClasses: [AnyClass]?) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false // fail fast into the retry/queue path
        config.timeoutIntervalForResource = 600
        if let protocolClasses { config.protocolClasses = protocolClasses }
        self.session = URLSession(configuration: config)
        self.auth = auth
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// The longest `Retry-After` waited out inside a dictation, as the Gemini
    /// path waits out a 429; anything longer fails into History instead.
    static let maxInlineWait: TimeInterval = 8

    /// `waitsOnce` names the replies whose `Retry-After` is worth one wait
    /// and one resend, within the deadline; any other reply is mapped at once.
    public func post(
        _ url: URL, multipart: Multipart, deadline: TimeInterval, label: String,
        waitsOnce: (Int, Data) -> Bool = { _, _ in false },
        error mapError: (Int, Data) -> TranscriptionError
    ) async throws -> Data {
        try await post(url, body: multipart.finished(), contentType: multipart.contentType,
                       deadline: deadline, label: label, waitsOnce: waitsOnce, error: mapError)
    }

    public func post(
        _ url: URL, body: Data, contentType: String, deadline: TimeInterval, label: String,
        waitsOnce: (Int, Data) -> Bool = { _, _ in false },
        error mapError: (Int, Data) -> TranscriptionError
    ) async throws -> Data {
        let started = ContinuousClock.now
        let (data, http) = try await send(url, body: body, contentType: contentType, deadline: deadline)
        if http.statusCode == 200 { return data }
        if waitsOnce(http.statusCode, data),
           let wait = Self.inlineWait(retryAfter: Self.retryAfter(http),
                                      elapsed: (ContinuousClock.now - started) / .seconds(1), deadline: deadline) {
            Log.transcription.info("\(label, privacy: .public): HTTP \(http.statusCode), Retry-After \(wait, format: .fixed(precision: 1))s — waiting once")
            // `try?`, as the Gemini path waits: a cancelled wait goes on to a
            // send that fails as a transport error, which the retry queue
            // keeps retryable, where a bare CancellationError fails the row.
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            let remaining = deadline - (ContinuousClock.now - started) / .seconds(1)
            let (retried, retriedHTTP) = try await send(url, body: body, contentType: contentType, deadline: max(remaining, 0))
            if retriedHTTP.statusCode == 200 { return retried }
            throw failure(retriedHTTP.statusCode, retried, label: label, mapError)
        }
        throw failure(http.statusCode, data, label: label, mapError)
    }

    /// The wait before the one resend, or nil when there is none: no hint, a
    /// hint longer than `maxInlineWait`, or one that, with what the first
    /// request already took, would not leave the resend any of the deadline.
    static func inlineWait(retryAfter: TimeInterval?, elapsed: TimeInterval, deadline: TimeInterval) -> TimeInterval? {
        guard let wait = retryAfter, wait <= maxInlineWait, elapsed + wait < deadline else { return nil }
        return wait
    }

    /// `Retry-After` as delay-seconds, the whole number RFC 9110 §10.2.3
    /// allows, which is also all .NET parses there, so both apps wait for the
    /// same replies. The HTTP-date form is not waited for.
    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let header = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
              !header.isEmpty, header.allSatisfy({ $0.isASCII && $0.isNumber }), let seconds = Int(header) else { return nil }
        return TimeInterval(seconds)
    }

    private func failure(
        _ status: Int, _ data: Data, label: String, _ mapError: (Int, Data) -> TranscriptionError
    ) -> TranscriptionError {
        let error = mapError(status, data)
        Log.transcription.error("\(label, privacy: .public): HTTP \(status) → \(String(describing: error), privacy: .private)")
        return error
    }

    private func send(_ url: URL, body: Data, contentType: String, deadline: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = deadline
        for (header, value) in auth() { request.setValue(value, forHTTPHeaderField: header) }
        request.httpBody = body

        let data: Data
        let response: URLResponse
        do {
            // URLRequest.timeoutInterval is an IDLE timer; the overall deadline
            // is enforced the same way GeminiClient does it.
            (data, response) = try await GeminiClient.withDeadline(seconds: deadline) { [session, request] in
                try await session.data(for: request)
            }
        } catch is GeminiClient.DeadlineExceeded {
            throw TranscriptionError.timeout
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                throw TranscriptionError.offline
            case .timedOut:
                throw TranscriptionError.timeout
            default:
                throw TranscriptionError.network(error.code.rawValue.description)
            }
        }
        guard let http = response as? HTTPURLResponse else {
            throw TranscriptionError.network("non-http")
        }
        return (data, http)
    }

    /// For key checks: the body and status, or nil when no answer came back.
    public func get(_ url: URL) async -> (Data, Int)? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        for (header, value) in auth() { request.setValue(value, forHTTPHeaderField: header) }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        return (data, http.statusCode)
    }
}
