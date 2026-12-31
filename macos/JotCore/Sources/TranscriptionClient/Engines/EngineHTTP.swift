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
    public static func flac(from cafURL: URL, frames: Range<Int64>? = nil) throws -> Data {
        let flacURL = RetentionPolicy.uploadURL(in: cafURL.deletingLastPathComponent())
        defer { RetentionPolicy.removeAudioFile(flacURL) }
        let encoded = try FLACEncoder.encode(cafURL: cafURL, flacURL: flacURL, frames: frames)
        Log.transcription.info("FLAC \(encoded.byteCount) bytes in \(Int(encoded.encodeSeconds * 1000))ms")
        return try Data(contentsOf: encoded.url)
    }
}

/// A multipart/form-data body, built in field order — some APIs (xAI) ignore
/// fields that follow the file.
public struct Multipart: Sendable {
    public let boundary: String
    private(set) var body = Data()

    public init(boundary: String = "jot-\(UUID().uuidString)") {
        self.boundary = boundary
    }

    init(
        fields: [(name: String, value: String)],
        fileField: String = "file",
        filename: String,
        contentType: String,
        data: Data
    ) {
        self.init()
        for field in fields { self.field(field.name, field.value) }
        self.file(fileField, filename: filename, contentType: contentType, data: data)
    }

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

/// An automatic 307/308 can replay the audio even if the redirected
/// request loses its authorization header. These endpoints are final.
/// URLSessionTaskDelegate redirect callback, Apple docs, 2026-12-30.
final class RefuseUploadRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// The transport every engine shares: one ephemeral session, the overall
/// deadline, URLError → failure-matrix mapping. What differs per service —
/// the URL, the auth headers, the body, the status mapping — is passed in.
public final class EngineHTTP: Sendable {
    private let session: URLSession
    private let auth: @Sendable () throws -> [String: String]

    public convenience init(auth: @escaping @Sendable () -> [String: String]) {
        self.init(auth: auth, protocolClasses: nil)
    }

    /// `protocolClasses` lets a test answer the requests itself.
    init(auth: @escaping @Sendable () throws -> [String: String], protocolClasses: [AnyClass]?) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false // fail fast into the retry/queue path
        config.timeoutIntervalForResource = TimeoutPolicy.resourceCeiling
        if let protocolClasses { config.protocolClasses = protocolClasses }
        self.session = URLSession(configuration: config, delegate: RefuseUploadRedirects(), delegateQueue: nil)
        self.auth = auth
    }

    // OpenAI Create transcription, ElevenLabs Create transcript, Meta and
    // Grok Speech to Text, Microsoft MAI-Transcribe, checked 2026-12-31.
    enum Credential {
        case bearer, elevenLabs, microsoft
    }

    convenience init(_ credential: Credential, apiKey: @escaping @Sendable () -> String?,
                     protocolClasses: [AnyClass]?) {
        self.init(auth: {
            guard let key = APIKeyText.headerValue(apiKey()) else { throw TranscriptionError.auth }
            switch credential {
            case .bearer: return ["Authorization": "Bearer \(key)"]
            case .elevenLabs: return ["xi-api-key": key]
            case .microsoft: return ["Ocp-Apim-Subscription-Key": key]
            }
        }, protocolClasses: protocolClasses)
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
        isAuthorized: @escaping @Sendable () -> Bool = { true },
        modelGuidance: String? = nil,
        waitsOnce: (Int, Data) -> Bool = { _, _ in false },
        retryDelay: ((HTTPURLResponse, Data) -> TimeInterval?)? = nil,
        error mapError: (Int, Data) -> TranscriptionError
    ) async throws -> Data {
        try await post(url, body: multipart.finished(), contentType: multipart.contentType,
                       deadline: deadline, label: label, authorization: { [auth] in
                           let current = isAuthorized()
                           let headers = try auth()
                           guard current, isAuthorized() else { throw TranscriptionError.retryManually }
                           return headers
                       }, waitsOnce: waitsOnce, retryDelay: retryDelay) { status, data in
            // Apply the shared classifier before throwing away server prose.
            // It can repeat an API key, resource name or private screen hint.
            let error = mapError(status, data)
            switch error {
            case .badRequest where status == 413:
                return AudioLimits.unsupportedMedia("This recording is too large for the selected service.")
            case .badRequest where status == 415:
                return AudioLimits.unsupportedMedia("The selected service cannot read this audio format.")
            case .badRequest: return .badRequest("The service rejected this request (HTTP \(status)).")
            case .modelUnavailable: return .modelUnavailable(model: label, detail: modelGuidance)
            case .network: return .network("http_\(status)")
            default: return error
            }
        }
    }

    public func post(
        _ url: URL, body: Data, contentType: String, deadline: TimeInterval, label: String,
        authorization: (@Sendable () throws -> [String: String])? = nil,
        waitsOnce: (Int, Data) -> Bool = { _, _ in false },
        retryDelay: ((HTTPURLResponse, Data) -> TimeInterval?)? = nil,
        error mapError: (Int, Data) -> TranscriptionError
    ) async throws -> Data {
        let started = ContinuousClock.now
        let (data, http) = try await send(url, body: body, contentType: contentType, deadline: deadline, authorization: authorization)
        if http.statusCode == 200 { return data }
        let hint = retryDelay?(http, data) ?? Self.retryAfter(http)
        if waitsOnce(http.statusCode, data),
           let wait = Self.inlineWait(retryAfter: hint,
                                      elapsed: (ContinuousClock.now - started) / .seconds(1), deadline: deadline) {
            Log.transcription.info("\(label, privacy: .private): HTTP \(http.statusCode), Retry-After \(wait, format: .fixed(precision: 1))s — waiting once")
            // Task.sleep throws on cancellation (Swift Task reference, 2026-12-27).
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            let remaining = deadline - (ContinuousClock.now - started) / .seconds(1)
            // The wait can fit but wake late. Preserve the original HTTP
            // failure instead of starting another upload with no time left.
            guard remaining > 0 else { throw failure(http.statusCode, data, label: label, mapError) }
            let (retried, retriedHTTP) = try await send(url, body: body, contentType: contentType, deadline: remaining, authorization: authorization)
            if retriedHTTP.statusCode == 200 { return retried }
            throw failure(retriedHTTP.statusCode, retried, label: label, mapError)
        }
        throw failure(http.statusCode, data, label: label, mapError)
    }

    /// The wait before the one resend, or nil when there is none: no hint, a
    /// hint longer than `maxInlineWait`, or one that, with what the first
    /// request already took, would not leave the resend any of the deadline.
    static func inlineWait(retryAfter: TimeInterval?, elapsed: TimeInterval, deadline: TimeInterval) -> TimeInterval? {
        guard let wait = retryAfter, wait >= 0, wait <= maxInlineWait, elapsed + wait < deadline else { return nil }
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
        Log.transcription.error("\(label, privacy: .private): HTTP \(status) → \(error.errorCode, privacy: .public)")
        return error
    }

    /// One dispatch. Providers with their own retry policy inspect the response
    /// headers and use this directly, without nesting another retry loop.
    func send(
        _ url: URL, body: Data, contentType: String, deadline: TimeInterval,
        authorization: (@Sendable () throws -> [String: String])? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let started = ContinuousClock.now
        let headers = try authorization?() ?? auth()
        let remaining = deadline - (ContinuousClock.now - started) / .seconds(1)
        guard remaining > 0 else { throw TranscriptionError.timeout }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = remaining
        for (header, value) in headers { request.setValue(value, forHTTPHeaderField: header) }
        request.httpBody = body

        let data: Data
        let response: URLResponse
        do {
            // URLRequest.timeoutInterval is an IDLE timer; enforce the overall deadline.
            (data, response) = try await TimeoutPolicy.withDeadline(seconds: remaining) { [session, request] in
                try Task.checkCancellation()
                return try await session.data(for: request)
            }
        } catch is TimeoutPolicy.DeadlineExceeded {
            throw TranscriptionError.timeout
        } catch let error as URLError {
            try Task.checkCancellation()
            switch error.code {
            // Not `.networkConnectionLost`: that is one dropped connection on a
            // working network (a stale keep-alive socket), and as `.offline` the
            // dictation was parked instead of sent again.
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                throw TranscriptionError.offline
            case .timedOut:
                throw TranscriptionError.timeout
            default:
                throw TranscriptionError.network(error.code.rawValue.description)
            }
        }
        try Task.checkCancellation()
        guard (ContinuousClock.now - started) / .seconds(1) < deadline else { throw TranscriptionError.timeout }
        guard let http = response as? HTTPURLResponse else {
            throw TranscriptionError.network("non-http")
        }
        guard !(300...399).contains(http.statusCode) else { throw TranscriptionError.retryManually }
        return (data, http)
    }

    /// For key checks and probes: the body and status, or nil when no answer came back.
    public func get(_ url: URL, timeout: TimeInterval = 10, headers: [String: String]? = nil) async -> (Data, Int)? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        guard let resolved = try? headers ?? auth() else { return nil }
        for (header, value) in resolved { request.setValue(value, forHTTPHeaderField: header) }
        guard let (data, response) = try? await session.data(for: request),
              !Task.isCancelled, let http = response as? HTTPURLResponse,
              !(300...399).contains(http.statusCode) else { return nil }
        return (data, http.statusCode)
    }

    /// Standard key check shared across cloud providers: 408/429/5xx are
    /// `.unreachable` (never a verdict on the key), `acceptedStatuses` are
    /// `.valid` (after optional `on200` inspection), everything else `.rejected`.
    func validateKey(
        _ url: URL,
        headers: [String: String]? = nil,
        acceptedStatuses: Set<Int> = [200],
        on200: ((Data) -> GeminiClient.KeyCheck)? = nil,
        on404: String? = nil
    ) async -> GeminiClient.KeyCheck {
        guard let resolved = try? headers ?? auth() else { return .rejected(nil) }
        guard let (data, status) = await get(url, headers: resolved) else { return .unreachable }
        if status == 200, let on200 { return on200(data) }
        if acceptedStatuses.contains(status) { return .valid }
        switch status {
        case 408, 429, 500...599:
            return .unreachable
        case 404: return .rejected(on404)
        default:
            return .rejected(nil)
        }
    }

    static func extractString(from data: Data, key: String = "text") throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = json[key] as? String else {
            throw TranscriptionError.network("unparseable transcribe response")
        }
        return value
    }

    /// Baseline HTTP status → `TranscriptionError` mapping shared by non-Gemini engines.
    static func standardError(status: Int, message: String?, model: String) -> TranscriptionError {
        switch status {
        case 401, 403: return .auth
        case 400, 413, 415, 422: return .badRequest(message ?? "http_\(status)")
        case 404: return .modelUnavailable(model: model, detail: message)
        case 429: return .rateLimitedTransient
        case 500...599: return .network("http_\(status)")
        default: return .network(message ?? "http_\(status)")
        }
    }

    /// One silent retry after 500 ms for transient failure classes.
    static func withTransientRetry<T>(
        label: String,
        retryLocalModel: Bool = false,
        _ work: () async throws -> T
    ) async throws -> T {
        do {
            return try await work()
        } catch let error as TranscriptionError {
            let shouldRetry: Bool
            switch error {
            case .network, .timeout: shouldRetry = true
            case .localModel: shouldRetry = retryLocalModel
            default: shouldRetry = false
            }
            guard shouldRetry else { throw error }
            Log.transcription.info("\(label, privacy: .private) retrying after \(error.errorCode, privacy: .public)")
            try await Task.sleep(nanoseconds: 500_000_000)
            return try await work()
        }
    }
}
