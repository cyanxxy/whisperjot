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
import CryptoKit

/// Transcription seam. M3 provides the Gemini implementation; tests use fakes.
public protocol TranscriptionServicing: Sendable {
    /// Returns (rawTranscript, cleanedTranscript). Throws TranscriptionError.
    func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult
}

public struct TranscriptionResult: Equatable, Sendable {
    public var rawTranscript: String
    public var cleanedTranscript: String
    public var modelID: String
    /// The model stopped before the end of the audio, so words may be missing.
    /// The text is still worth having; the recording must be kept with it.
    public var isPartial: Bool

    public init(rawTranscript: String, cleanedTranscript: String, modelID: String, isPartial: Bool = false) {
        self.rawTranscript = rawTranscript
        self.cleanedTranscript = cleanedTranscript
        self.modelID = modelID
        self.isPartial = isPartial
    }
}

public enum TranscriptionError: Error, Equatable, Sendable {
    case offline
    case network(String)
    /// Permanent request failure (400) — retrying is pointless (audit #3).
    case badRequest(String)
    /// 401 — the key itself was rejected.
    case auth
    /// 403/404 — key is fine but this model is gated, renamed, or unknown.
    /// Distinct from .auth: "fix your key" is the WRONG advice here.
    case modelUnavailable(model: String, detail: String?)
    /// 429 that is a real daily/hard quota.
    case rateLimitedDaily
    /// 429 per-minute throttle — clears on its own; retryable.
    case rateLimitedTransient
    /// Credit, billing or project access requires an account change.
    case accountAction
    case openRouterLimit(OpenRouter.Budget, reset: Date?)
    case retryAfter(Date)
    case retryManually
    case timeout
    /// The model on this Mac failed — a load, the compute device, a run that
    /// never answered. Not `.network` or `.timeout`: those mean "the path may
    /// be down", and with the Mac offline they park a recording to wait for a
    /// network this model never uses.
    case localModel(String)
    case emptyTranscript
    /// The detector heard speech or the service returned words in a rejected
    /// language. An empty result here cannot establish silence.
    case untranscribedSpeech
    /// The speech detector heard no speech, so nothing was sent (F9b). Not a
    /// failure: a quiet discard, decided before the request rather than after
    /// an empty answer. Only the detector raises this — never a model.
    case noSpeech
    case safetyBlocked

    /// Persisted `SessionMeta.errorCode` for this error (pinned by shared vectors).
    var errorCode: String {
        switch self {
        case .offline: return "offline"
        case .network: return "network"
        case .badRequest: return "bad_request"
        case .auth: return "auth"
        case .modelUnavailable: return "model"
        case .rateLimitedDaily: return "quota"
        case .rateLimitedTransient: return "rate_limit"
        case .openRouterLimit(_, let reset): return reset == nil ? "account_action" : "retry_after"
        case .accountAction: return "account_action"
        case .retryAfter: return "retry_after"
        case .retryManually: return "manual_retry"
        case .timeout: return "timeout"
        case .localModel: return "local_model"
        case .emptyTranscript, .untranscribedSpeech: return "empty"
        case .noSpeech: return "no_speech"
        case .safetyBlocked: return "safety"
        }
    }

    var failure: DictationFailure {
        switch self {
        case .offline, .network: return .network
        case .badRequest: return .badRequest
        case .auth: return .auth
        case .modelUnavailable: return .modelAccess
        case .rateLimitedDaily, .accountAction, .openRouterLimit: return .quotaExhausted
        case .retryAfter: return .rateLimited
        case .retryManually: return .badRequest
        case .rateLimitedTransient: return .rateLimited
        case .timeout: return .timeout
        case .localModel: return .localModel
        case .emptyTranscript, .untranscribedSpeech, .noSpeech: return .validation
        case .safetyBlocked: return .safetyBlocked
        }
    }

    var retryDate: Date? {
        if case .openRouterLimit(_, let reset) = self { return reset }
        if case .retryAfter(let date) = self { return date }
        return nil
    }

    var errorDetail: String? {
        switch self {
        case .openRouterLimit(let limit, _): return limit.rawValue
        case .badRequest(let message), .localModel(let message): return message
        case .modelUnavailable(let model, let detail): return detail ?? "model \(model) not accessible"
        default: return nil
        }
    }
}

extension TranscriptionServicing {
    /// Transcribes a persisted CAF for retry or crash recovery, estimating duration if missing.
    func transcribeSaved(
        _ meta: SessionMeta, cafURL: URL, context: DictationContext
    ) async throws -> TranscriptionResult {
        var context = context
        context.isSaved = true
        return try await transcribe(
            audioURL: cafURL,
            durationSeconds: meta.audioDurationSeconds
                ?? FileLayout.estimatedDuration(ofCAF: cafURL)
                ?? 60,
            context: context
        )
    }
}

/// Snapshot of where the user was dictating, captured at hotkey-down.
public struct DictationContext: Equatable, Sendable {
    /// Fixed before speech detection or live setup can suspend.
    public var provider: SettingsStore.TranscriptionProvider?
    var geminiConfig: GeminiConfig?
    var credentialVersion: UUID?
    var serviceRequest: ServiceRequest?
    var openRouterModel: String?
    var tinyASRSelection: TinyASRSelection?
    // Per-invocation options. Only fields that identify an authorized
    // destination are copied to the durable SessionMeta.
    var batchModel: String?
    var liveModel: String?
    var microsoftResource: String?
    var appleSpeechLocale: Locale?
    var parakeetVariant: ParakeetVariant?
    var skipParakeetBoost = false

    /// One snapshot before any suspension. No credential material leaves the key store.
    mutating func select(_ provider: SettingsStore.TranscriptionProvider) {
        self.provider = provider
        let settings = SettingsStore()
        parakeetVariant = provider == .parakeet ? settings.parakeetVariant : nil
        skipParakeetBoost = false
        credentialVersion = provider.keychainAccount.map { KeychainStore.credentialVersion(for: $0) }
        serviceRequest = ServiceRequest(provider: provider, configuration: settings.configuration(of: provider),
                                        credentialVersion: credentialVersion)
        geminiConfig = provider == .gemini ? settings.geminiConfig : nil
        openRouterModel = provider == .openRouter ? OpenRouter.model : nil
        tinyASRSelection = provider == .tinyASR ? settings.tinyASRSelection : nil
        microsoftResource = provider == .microsoft ? settings.microsoftResource.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        appleSpeechLocale = provider == .appleSpeech ? settings.appleSpeechLocale ?? .current : nil
        switch provider {
        case .microsoft, .openAI, .elevenLabs, .xai, .meta:
            batchModel = settings.modelOverride(for: provider) ?? ProviderServices.defaultModel(for: provider)
        default: batchModel = nil
        }
        liveModel = switch provider {
        case .gemini: settings.geminiLiveModelOverride ?? LiveSetup.defaultModel
        case .microsoft: settings.microsoftStreamingDeployment
        case .xai: batchModel
        default: nil
        }
    }

    var requestedModel: String? { openRouterModel ?? tinyASRSelection?.modelID }
    var requestedRevision: String? { provider == .tinyASR ? TinyASRCatalog.revision : nil }

    /// Compare destinations on recovery without saving the gateway URL or query.
    /// CryptoKit SHA256.hash(data:), Apple reference checked 2026-12-31.
    /// Azure resource names are host labels. Match the Windows uppercase key.
    var endpointID: String? {
        guard let value = geminiConfig?.endpoint.absoluteString ?? microsoftResource.map(Microsoft.resourceIdentity) else {
            return nil
        }
        return Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    public static func manualRetrySelection() -> DictationContext? {
        guard let provider = SettingsStore().selectedProvider else { return nil }
        var context = DictationContext()
        context.select(provider)
        return context
    }

    var geminiStillAuthorized: Bool {
        guard let geminiConfig else { return true }
        return SettingsStore().geminiConfig.endpoint == geminiConfig.endpoint
            && credentialVersion == KeychainStore.credentialVersion(for: .gemini)
    }

    var authorizationIsCurrent: Bool {
        switch provider {
        case .microsoft:
            guard let microsoftResource else { return false }
            return Microsoft.isCurrent(resource: microsoftResource, version: credentialVersion)
        case .openRouter: return credentialVersion == KeychainStore.credentialVersion(for: .openRouter)
        case .xai: return credentialVersion == KeychainStore.credentialVersion(for: .xai)
        default: return geminiStillAuthorized
        }
    }

    public var targetAppBundleID: String?
    public var targetAppName: String?
    public var targetPID: pid_t?
    /// Vocabulary hints from the window being dictated into, when the user
    /// opted in. Gathered while they speak; never persisted, so a retry or a
    /// recovery transcribes without them.
    public var screenTerms: [String]
    /// The user pressed Retry on this recording: they say there is speech in
    /// it, so the speech detector does not get to refuse it again.
    public var wasAskedForAgain = false
    /// Decoding a recording already in History, not one the user is waiting to
    /// see typed. On this Mac it gives way to a dictation (`LocalTurn`).
    var isSaved = false

    /// Whether an answer could be what the user said (`SpokenLanguages`). A
    /// recording they pressed Retry on is never refused: they will read it.
    func accepts(from settings: SettingsStore) -> (String) -> Bool {
        let languages = wasAskedForAgain ? .automatic : (tinyASRSelection?.spokenLanguages ?? settings.spokenLanguages)
        return { languages.couldHaveWritten($0) }
    }

    public init(
        targetAppBundleID: String? = nil,
        targetAppName: String? = nil,
        targetPID: pid_t? = nil,
        screenTerms: [String] = []
    ) {
        self.targetAppBundleID = targetAppBundleID
        self.targetAppName = targetAppName
        self.targetPID = targetPID
        self.screenTerms = screenTerms
    }
}

/// Insertion seam. M4 provides the AX/paste ladder; tests use fakes.
public protocol TextInserting {
    /// `allowSubmit: false` for text the user has to read before it is sent.
    @MainActor func insert(_ text: String, context: DictationContext, allowSubmit: Bool) async -> InsertionOutcome
}

public enum InsertionOutcome: Equatable, Sendable {
    case inserted
    case frontmostChanged
    case fellBackToClipboard
    /// Secure input active — text stays in History only, never on the clipboard.
    case blockedSecureField
}
