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

/// Microsoft's MAI-Transcribe-2.5 on an Azure "Microsoft Foundry resource for
/// Speech", from the Learn reference as of 2026-10-18 (api-version
/// 2025-10-15). Both the batch and the streaming host are named after the
/// user's resource, so the resource name is the one piece of configuration
/// besides the key.
///
/// 2.5 takes the request 2 did — "MAI-Transcribe in Azure Speech", read
/// 2026-12-04: `enhancedMode.model` is "MAI-Transcribe-2" or
/// "MAI-Transcribe-2.5", both models take the same parameters and run in the
/// same regions. It is a public preview (Microsoft's announcement of
/// 2026-12-03) and has no streaming counterpart, so Live stays on
/// MAI-Transcribe-2-Streaming.
public enum Microsoft {
    public static let defaultModel = "MAI-Transcribe-2.5"
    /// The default, or the model pinned in Settings → Advanced; read per request.
    public static var model: String { SettingsStore().modelOverride(for: .microsoft) ?? defaultModel }
    public static let defaultStreamingDeployment = "MAI-Transcribe-2-Streaming"
    static let apiVersion = "2025-10-15"

    // Microsoft Learn, MAI-Transcribe and Realtime API, 2026-12-31.
    // Batch and live use different suffixes for the same resource name.
    static func resourceIdentity(_ input: String) -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Full Unicode uppercasing can turn a malformed name into a
        // different, valid host label, for example ß into SS.
        return name.utf8.allSatisfy { $0 < 128 } ? name.uppercased() : name
    }

    static func sameResource(_ resource: String, _ current: String) -> Bool {
        resourceIdentity(resource) == resourceIdentity(current)
    }

    static func isCurrent(resource: String, version: UUID?,
                          current: String = SettingsStore().microsoftResource) -> Bool {
        sameResource(resource, current) && version == KeychainStore.credentialVersion(for: .microsoft)
    }

    /// Where MAI-Transcribe is served for batch, per the Learn regions table
    /// as of 2026-12-27.
    public static let batchRegions = [
        "centralindia", "centralus", "eastus", "northeurope",
        "southeastasia", "swedencentral", "westeurope", "westus", "westus2",
    ]

    /// Why a typed resource name can't be used, or nil. It becomes a host
    /// name that receives the key, so only what Azure allows in one is let
    /// through: letters, digits and hyphens.
    public static func resourceNameProblem(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Enter your Azure resource name" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        guard name.unicodeScalars.allSatisfy(allowed.contains), !name.hasPrefix("-"), !name.hasSuffix("-") else {
            return "Just the resource's name — letters, digits and hyphens, not a URL"
        }
        return nil
    }

    static func transcribeURL(resource: String) -> URL {
        URL(string: "https://\(resource).cognitiveservices.azure.com/speechtotext/transcriptions:transcribe?api-version=\(apiVersion)")!
    }

    static func localesURL(resource: String) -> URL {
        URL(string: "https://\(resource).cognitiveservices.azure.com/speechtotext/transcriptions/locales?api-version=\(apiVersion)")!
    }

    /// The `definition` part. `clean` drops fillers — Microsoft's equivalent
    /// of smart mode, so it follows the Smart transcription switch. Profanity
    /// is asked for unmasked: the service masks by default, and a dictation
    /// must be what was said. `locales` is omitted for automatic detection.
    static func definition(keywords: [String], clean: Bool, model: String = Microsoft.model) -> [String: Any] {
        var definition: [String: Any] = [
            "enhancedMode": [
                "enabled": true,
                "model": model,
                "modelOptions": ["transcribeStyle": clean ? "clean" : "verbatim"],
            ],
            "profanityFilterMode": "None",
        ]
        if !keywords.isEmpty { definition["phraseList"] = ["phrases": keywords] }
        return definition
    }

    /// Azure Transcribe 2025-10-15, checked 2026-12-26. Every combined
    /// phrase has string text. Only a genuinely empty list means no phrases.
    static func extractText(from data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let combined = json["combinedPhrases"] as? [[String: Any]] else {
            throw TranscriptionError.network("unparseable transcribe response")
        }
        return try combined.map { phrase in
            guard let text = phrase["text"] as? String else {
                throw TranscriptionError.network("unparseable transcribe response")
            }
            return text
        }.joined(separator: " ")
    }

    /// Azure's Error object — `code`, `message`, `innerError.code` — with or
    /// without an `error` wrapper (the reference shows the fields, not the
    /// nesting).
    static func errorInfo(from data: Data) -> (code: String?, inner: String?, message: String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil, nil) }
        let error = root["error"] as? [String: Any] ?? root
        let inner = (error["innerError"] ?? error["innererror"]) as? [String: Any]
        return (error["code"] as? String, inner?["code"] as? String, error["message"] as? String)
    }

    static func httpError(status: Int, data: Data) -> TranscriptionError {
        let info = errorInfo(from: data)
        switch status {
        case 400, 413, 415, 422:
            return .badRequest(info.message ?? info.inner ?? "http_\(status)")
        case 404:
            // The resource exists but does not serve this — usually a region without MAI-Transcribe.
            return .modelUnavailable(
                model: model,
                detail: (info.message.map { "\($0) " } ?? "") + "(MAI-Transcribe runs in \(batchRegions.joined(separator: ", ")))"
            )
        default:
            return EngineHTTP.standardError(status: status, message: info.message, model: model)
        }
    }
}

/// MAI-Transcribe-2.5 for a recording, through the synchronous transcription
/// endpoint: `audio` (the FLAC) and `definition` (JSON) as multipart.
public struct MicrosoftEngine: TranscriptionEngine {
    private let http: EngineHTTP
    private let resource: @Sendable () -> String
    private let clean: @Sendable () -> Bool
    private var selectedResource: String?
    private var selectedVersion: UUID?
    private var selectedModel: String?

    public init(
        apiKey: @escaping @Sendable () -> String?,
        resource: @escaping @Sendable () -> String,
        clean: @escaping @Sendable () -> Bool,
        protocolClasses: [AnyClass]? = nil
    ) {
        self.http = EngineHTTP(.microsoft, apiKey: apiKey, protocolClasses: protocolClasses)
        self.resource = resource
        self.clean = clean
    }

    public var modelID: String { selectedModel ?? Microsoft.model }

    public func forRequest(context: DictationContext) -> Self {
        var request = self
        request.selectedResource = context.microsoftResource ?? resource().trimmingCharacters(in: .whitespacesAndNewlines)
        request.selectedVersion = context.credentialVersion ?? KeychainStore.credentialVersion(for: .microsoft)
        request.selectedModel = context.batchModel ?? modelID
        return request
    }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        let name = selectedResource ?? resource().trimmingCharacters(in: .whitespacesAndNewlines)
        let version = selectedVersion ?? KeychainStore.credentialVersion(for: .microsoft)
        let authorized: @Sendable () -> Bool = {
            Microsoft.isCurrent(resource: name, version: version, current: resource())
        }
        if let problem = Microsoft.resourceNameProblem(name) {
            // A missing resource is a setup problem, not a bad request: the
            // queue keeps the recording until Settings changes.
            throw TranscriptionError.modelUnavailable(model: modelID, detail: problem)
        }
        guard Microsoft.sameResource(name, resource()) else { throw TranscriptionError.retryManually }
        let flac = try AudioUpload.flac(from: cafURL)
        let definition = try JSONSerialization.data(
            withJSONObject: Microsoft.definition(keywords: keywords, clean: clean(), model: modelID), options: [.sortedKeys]
        )
        var form = Multipart()
        form.field("definition", String(decoding: definition, as: UTF8.self), contentType: "application/json")
        form.file("audio", filename: "audio.flac", contentType: "audio/flac", data: flac)
        guard Microsoft.sameResource(name, resource()) else { throw TranscriptionError.retryManually }
        let data = try await http.post(
            Microsoft.transcribeURL(resource: name), multipart: form, deadline: deadline,
            label: modelID, isAuthorized: authorized,
            modelGuidance: "MAI-Transcribe runs in \(Microsoft.batchRegions.joined(separator: ", ")).",
            error: Microsoft.httpError
        )
        return try Microsoft.extractText(from: data)
    }

    /// The locales list: needs the key and the resource, costs nothing.
    /// It cannot tell whether the resource's region serves MAI — the first
    /// dictation does, as a model error naming the regions that do.
    public func validateKey() async -> GeminiClient.KeyCheck {
        let name = resource().trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Microsoft.resourceNameProblem(name) { return .rejected(problem) }
        return await http.validateKey(Microsoft.localesURL(resource: name))
    }
}

/// MAI-Transcribe-2-Streaming over Azure's realtime WebSocket (modelled on
/// OpenAI's Realtime API). The server speaks first (`session.created`), the
/// session is configured once with turn detection off — Jot decides turns
/// from the hotkey — and the turn ends with an explicit commit.
///
/// Only `…transcription.completed` is final text. Deltas are display: the
/// reference says to append them as they come, and the completed transcript
/// is the same words, so taking both would double them.
public struct MicrosoftLiveDialect: LiveDialect {
    public let deployment: String

    public init(deployment: String) {
        self.deployment = deployment
    }

    public static func url(resource: String) -> URL {
        URL(string: "wss://\(resource).services.ai.azure.com/mai/v1/realtime?intent=transcription")!
    }

    func sessionUpdate() -> LiveFrame {
        .json([
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": 16_000],
                        "transcription": ["model": deployment, "language": NSNull()],
                        "turn_detection": NSNull(),
                        "noise_reduction": NSNull(),
                    ],
                ],
            ],
        ])
    }

    public func handshakeReply(to data: Data) -> [LiveFrame] {
        Self.type(of: data) == "session.created" ? [sessionUpdate()] : []
    }

    public func audioFrame(_ pcm: Data) -> LiveFrame {
        .json(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
    }

    public func turnEndFrames() -> [LiveFrame] { [.json(["type": "input_audio_buffer.commit"])] }

    public func decode(_ data: Data) -> [LiveEvent] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = json["type"] as? String else { return [] }
        switch type {
        case "session.updated":
            return [.setupComplete]
        case "conversation.item.input_audio_transcription.intermediate":
            return (json["intermediate"] as? String).flatMap { $0.isEmpty ? nil : [.partial($0)] } ?? []
        case "conversation.item.input_audio_transcription.delta":
            return (json["delta"] as? String).flatMap { $0.isEmpty ? nil : [.partialDelta($0)] } ?? []
        case "conversation.item.input_audio_transcription.completed":
            let text = (json["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (text.isEmpty ? [] : [.final(text)]) + [.turnComplete]
        case "error", "conversation.item.input_audio_transcription.failed":
            let error = json["error"] as? [String: Any]
            return [.failed(error?["message"] as? String ?? json["message"] as? String ?? type)]
        default:
            return []
        }
    }

    static func type(of data: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["type"] as? String
    }
}
