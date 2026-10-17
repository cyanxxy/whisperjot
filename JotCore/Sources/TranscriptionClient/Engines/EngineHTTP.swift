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

    public init(auth: @escaping @Sendable () -> [String: String]) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false // fail fast into the retry/queue path
        config.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: config)
        self.auth = auth
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func post(
        _ url: URL, multipart: Multipart, deadline: TimeInterval, label: String,
        error mapError: (Int, Data) -> TranscriptionError
    ) async throws -> Data {
        try await post(url, body: multipart.finished(), contentType: multipart.contentType,
                       deadline: deadline, label: label, error: mapError)
    }

    public func post(
        _ url: URL, body: Data, contentType: String, deadline: TimeInterval, label: String,
        error mapError: (Int, Data) -> TranscriptionError
    ) async throws -> Data {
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
        guard http.statusCode == 200 else {
            let error = mapError(http.statusCode, data)
            Log.transcription.error("\(label, privacy: .public): HTTP \(http.statusCode) → \(String(describing: error), privacy: .private)")
            throw error
        }
        return data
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
