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

public extension Notification.Name {
    /// Posted after any SettingsStore write and after Keychain API-key writes,
    /// with `object` = the key ("showIdleIndicator", "apiKey", …). Runtime
    /// surfaces that render a setting (pill, status line, hotkey engine) observe
    /// this so toggles take effect the moment they're flipped — never "on the
    /// next unrelated transition".
    static let gtSettingDidChange = Notification.Name("com.ammaar.jot.setting-changed")
}

/// UserDefaults-backed settings (M3 minimal; the Settings UI lands at M7).
/// Endpoint + model IDs are overridable because preview models get renamed.
public struct SettingsStore: Sendable {
    // Computed, not a stored global: UserDefaults is not Sendable, and
    // `.standard` is the framework's own cached singleton either way.
    private static var defaults: UserDefaults { .standard }

    public init() {}

    private static func set(_ value: Any?, forKey key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: .gtSettingDidChange, object: key)
    }

    private static func bool(_ key: String, default fallback: Bool = false) -> Bool {
        defaults.object(forKey: key) as? Bool ?? fallback
    }

    private static func rawEnum<T: RawRepresentable>(_ key: String, default fallback: T) -> T where T.RawValue == String {
        defaults.string(forKey: key).flatMap(T.init(rawValue:)) ?? fallback
    }

    private static func trimmed(_ raw: String?) -> String? {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty ?? true) ? nil : value
    }

    /// Single source of truth for endpoint-override validity — the Settings UI
    /// warning and the effective config MUST use the same predicate, or one of
    /// them lies about which endpoint is in use.
    public static func usableEndpointURL(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              GeminiConfig.endpointOverrideProblem(raw) == nil else {
            return nil
        }
        return URL(string: raw)
    }

    /// True once the user finished onboarding — a deliberate "I'll add it later"
    /// must not re-trap them in the wizard every launch.
    public var hasCompletedOnboarding: Bool { Self.bool("hasCompletedOnboarding") }
    public func setHasCompletedOnboarding(_ done: Bool) { Self.set(done, forKey: "hasCompletedOnboarding") }

    public var geminiConfig: GeminiConfig {
        var config = GeminiConfig()
        if let url = Self.usableEndpointURL(endpointOverride) { config.endpoint = url }
        if let model = transcribeModelOverride, !model.isEmpty { config.transcribeModel = model }
        return config
    }

    /// Double-tap the dictation key to lock hands-free. OFF by default: firm taps
    /// routinely exceed the hold threshold; the timing-free gesture is Space-while-holding.
    public var doubleTapLockEnabled: Bool { Self.bool("doubleTapLock") }
    public func setDoubleTapLock(_ enabled: Bool) { Self.set(enabled, forKey: "doubleTapLock") }

    /// Show the resting dot at the bottom of the screen when idle.
    public var showIdleIndicator: Bool { Self.bool("showIdleIndicator", default: true) }
    public func setShowIdleIndicator(_ show: Bool) { Self.set(show, forKey: "showIdleIndicator") }

    public var soundsEnabled: Bool { Self.bool("soundsEnabled", default: true) }
    public func setSoundsEnabled(_ enabled: Bool) { Self.set(enabled, forKey: "soundsEnabled") }

    public var hotkeyKey: HotkeyKey { Self.rawEnum("hotkeyKey", default: .fn) }
    public func setHotkeyKey(_ key: HotkeyKey) { Self.set(key.rawValue, forKey: "hotkeyKey") }

    // MARK: - Formatting policy

    /// Native `mode: "smart"` — the default transcription path.
    public var smartTranscriptionEnabled: Bool { Self.bool("smartTranscription", default: true) }
    public func setSmartTranscription(_ enabled: Bool) { Self.set(enabled, forKey: "smartTranscription") }

    /// The languages the user dictates in; empty lets each service work it out.
    public var spokenLanguages: SpokenLanguages {
        SpokenLanguages(Self.defaults.stringArray(forKey: "spokenLanguages") ?? [])
    }
    public func setSpokenLanguages(_ languages: SpokenLanguages) {
        Self.set(languages.codes.isEmpty ? nil : languages.codes, forKey: "spokenLanguages")
    }

    /// Judge speech relative to the room instead of by fixed thresholds, which
    /// any occupied room clears: the mic then stayed open 1.5 s past key-up.
    /// (The key keeps its first name so a choice already made still counts.)
    public var experimentalNoiseHandling: Bool { Self.bool("experimentalNoiseHandling", default: true) }
    public func setExperimentalNoiseHandling(_ enabled: Bool) { Self.set(enabled, forKey: "experimentalNoiseHandling") }

    /// Put pasted words on the clipboard as a promise and see it read. Without
    /// it a paste no app took is reported as inserted, and the clipboard
    /// restore then takes the words away too.
    public var pasteWaitsForRead: Bool { Self.bool("pasteWaitsForRead", default: true) }
    public func setPasteWaitsForRead(_ enabled: Bool) { Self.set(enabled, forKey: "pasteWaitsForRead") }

    /// Press Return once the words are inserted (checks every paste like `pasteWaitsForRead`).
    public var submitsAfterInsert: Bool { Self.bool("submitsAfterInsert") }
    public func setSubmitsAfterInsert(_ enabled: Bool) { Self.set(enabled, forKey: "submitsAfterInsert") }

    /// Which GGUF model transcribes when that service is chosen.
    public var ggufModel: GGUFCatalog.Artifact? {
        Self.defaults.string(forKey: "ggufModel").flatMap(GGUFCatalog.artifact(id:))
    }
    public func setGGUFModel(_ id: String?) {
        Self.set(id, forKey: Self.usesTinyMarker ? "previousGGUFModel" : "ggufModel")
    }

    /// Keep pack and language together. UserDefaults writes are independent
    /// (Apple Foundation UserDefaults, checked 2026-12-30).
    public var tinyASRSelection: TinyASRSelection? {
        guard let pair = Self.defaults.stringArray(forKey: "tinyASRSelection"), pair.count == 2 else { return nil }
        return TinyASRSelection(packID: pair[0], language: pair[1])
    }

    public func setTinyASRSelection(_ selection: TinyASRSelection?) {
        Self.set(selection.map { [$0.packID, $0.language] }, forKey: "tinyASRSelection")
    }

    /// Let the Dictionary bias Parakeet's decoder using the optional word-spotting model.
    public var parakeetVocabularyBoosting: Bool { Self.bool("parakeetVocabularyBoosting") }
    public func setParakeetVocabularyBoosting(_ enabled: Bool) { Self.set(enabled, forKey: "parakeetVocabularyBoosting") }

    /// Unload the on-device model after `localModelIdleMinutes` of inactivity.
    public var unloadLocalModelWhenIdle: Bool { Self.bool("unloadLocalModelWhenIdle") }
    public func setUnloadLocalModelWhenIdle(_ enabled: Bool) { Self.set(enabled, forKey: "unloadLocalModelWhenIdle") }

    /// Minutes before unloading an idle local model (clamped to 5...240).
    public var localModelIdleMinutes: Int {
        max(5, min(Self.defaults.object(forKey: "localModelIdleMinutes") as? Int ?? 15, 240))
    }
    public func setLocalModelIdleMinutes(_ minutes: Int) {
        Self.set(max(5, min(minutes, 240)), forKey: "localModelIdleMinutes")
    }

    /// Language override for Apple Speech; nil uses the Mac's language.
    public var appleSpeechLocale: Locale? {
        Self.defaults.string(forKey: "appleSpeechLocale").map(Locale.init(identifier:))
    }
    public func setAppleSpeechLocale(_ locale: Locale?) {
        Self.set(locale?.identifier(.bcp47), forKey: "appleSpeechLocale")
    }

    /// Run the on-device Silero VAD speech detector before transcribing (fails open).
    public var speechGate: Bool { Self.bool("speechGate", default: true) }
    public func setSpeechGate(_ enabled: Bool) { Self.set(enabled, forKey: "speechGate") }

    /// Stream audio while speaking and fall back to the saved CAF on any unclean close.
    public var liveTranscription: Bool { Self.bool("liveTranscription") }
    public func setLiveTranscription(_ enabled: Bool) { Self.set(enabled, forKey: "liveTranscription") }

    /// Learn dictionary words locally from user edits (~10s after insertion).
    public var learnFromEdits: Bool { Self.bool("learnFromEdits", default: true) }
    public func setLearnFromEdits(_ enabled: Bool) { Self.set(enabled, forKey: "learnFromEdits") }

    /// Opt-in vocabulary hints extracted from the focused window for the current dictation.
    public var useScreenContext: Bool { Self.bool("useScreenContext") }
    public func setUseScreenContext(_ enabled: Bool) { Self.set(enabled, forKey: "useScreenContext") }

    /// Live streams to the chosen service's own streaming API, so it runs only
    /// where that exists.
    public func liveTranscriptionActive(for provider: TranscriptionProvider) -> Bool {
        liveTranscription && provider.supportsLive
    }

    /// Which service turns the recording into text.
    public enum TranscriptionProvider: String, Sendable, CaseIterable {
        /// Gemini Transcribe 1 — the product, and the default.
        case gemini
        /// Meta's Muse Voice Transcribe on the Meta Model API.
        case meta
        /// Microsoft's MAI-Transcribe-2.5 on an Azure Speech resource; live is
        /// MAI-Transcribe-2-Streaming.
        case microsoft
        /// ElevenLabs Scribe.
        case elevenLabs
        /// OpenAI GPT-Transcribe.
        case openAI
        /// xAI Grok Voice Transcribe 2.0; streams too.
        case xai
        /// OpenRouter: many vendors' transcription models behind one key; the
        /// model is picked from its catalog in Transcription.
        case openRouter
        /// NVIDIA Parakeet TDT 0.6B v3, on this Mac. No key, no network once
        /// the model is downloaded.
        case parakeet
        /// Apple's own on-device model, through the Speech framework. No key,
        /// no network, and nothing for Jot to download: the assets are the
        /// OS's and Settings asks it to fetch them.
        case appleSpeech
        /// A GGUF model on transcribe.cpp's Metal runtime (Whisper,
        /// Qwen3-ASR, SenseVoice, …), for the languages and trade-offs
        /// Parakeet does not cover. Only offered in a build that has the
        /// native runtime (`TranscribeNative.isAvailable`).
        case gguf
        case tinyASR = "tinyasr"

        /// The Keychain item holding this service's key; nil for a local model.
        public var keychainAccount: KeychainStore.Account? {
            switch self {
            case .gemini: return .gemini
            case .meta: return .meta
            case .microsoft: return .microsoft
            case .elevenLabs: return .elevenLabs
            case .openAI: return .openAI
            case .xai: return .xai
            case .openRouter: return .openRouter
            case .parakeet, .appleSpeech, .gguf, .tinyASR: return nil
            }
        }

        /// Transcribes on this Mac: no key to enter, and the dictation itself
        /// reaches no network. Having a Keychain item and being a cloud
        /// service are the same question, so this is that question named.
        public var isOnDevice: Bool { keychainAccount == nil }

        /// The services this build can actually offer, which is what every
        /// picker must iterate — never `allCases`.
        ///
        /// GGUF models need the transcribe.cpp runtime, an optional local
        /// build (`macos/scripts/build-transcribe.sh`) that a clean clone has
        /// never produced. Without it every model in the catalog would
        /// download and then refuse to load, so the card is not shown at all
        /// rather than offered as a dead end.
        ///
        /// Whatever is selected is always offered even so: a picker that hides
        /// the current choice shows nothing selected, leaving the user no way
        /// to see what to change away from.
        public static var offered: [TranscriptionProvider] {
            let selected = SettingsStore().transcriptionProvider
            return allCases.filter { provider in
                if provider == selected { return true }
                switch provider {
                case .gguf: return TranscribeNative.isAvailable
                case .tinyASR: return TinyASRRuntime.isAvailable
                default: return true
                }
            }
        }

        /// The company, for status lines ("Couldn't reach …").
        public var displayName: String {
            switch self {
            case .gemini: return "Gemini"
            case .meta: return "Meta Muse"
            case .microsoft: return "Microsoft"
            case .elevenLabs: return "ElevenLabs"
            case .openAI: return "OpenAI"
            case .xai: return "Grok"
            case .openRouter: return "OpenRouter"
            case .parakeet: return "Parakeet"
            case .appleSpeech: return "Apple Speech"
            case .gguf: return "Local model"
            case .tinyASR: return "Telegram TinyASR"
            }
        }

        /// The model, for the picker.
        public var modelName: String {
            switch self {
            case .gemini: return "Gemini Transcribe 1"
            case .meta: return "Meta Muse Voice Transcribe"
            case .microsoft: return "Microsoft MAI-Transcribe-2.5"
            case .elevenLabs: return "ElevenLabs Scribe v3"
            case .openAI: return "OpenAI GPT-Transcribe"
            case .xai: return "xAI Grok Voice Transcribe 2.0"
            // The slug is the only name every model in the catalog has.
            case .openRouter: return OpenRouter.model
            // What the user picked for this service, which is the only part
            // that varies: the variant for Parakeet, the language for Apple
            // Speech, the model file for GGUF. Where it runs is said by the
            // card's own badge, so it is not repeated here — and "Apple
            // Speech" under the title "Apple Speech" said nothing at all.
            case .parakeet: return SettingsStore().parakeetVariant.displayName
            case .appleSpeech:
                guard let locale = SettingsStore().appleSpeechLocale else { return "The Mac's language" }
                return locale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier(.bcp47)
            case .gguf: return SettingsStore().ggufModel?.displayName ?? "No model chosen"
            case .tinyASR:
                guard let choice = SettingsStore().tinyASRSelection else { return "Choose a language" }
                return choice.displayName
            }
        }

        /// Whether Live transcription has a streaming API to use here.
        public var supportsLive: Bool {
            switch self {
            // Parakeet streams locally while the key is held
            // (`ParakeetLiveTranscriber`); Apple's batch preset does not.
            case .gemini, .microsoft, .xai, .parakeet: return true
            // transcribe.cpp streams, but Jot's GGUF path is whole-clip for
            // now: the streaming surface is a separate piece of work.
            case .meta, .elevenLabs, .openAI, .openRouter, .appleSpeech, .gguf, .tinyASR: return false
            }
        }

        /// Why the model saved for this service can't be used, or nil. Only an
        /// OpenRouter pin is kept unusable instead of falling back.
        public var modelProblem: String? {
            self == .openRouter ? SettingsStore.modelOverrideProblem(OpenRouter.model, for: self) : nil
        }

        /// Whether the Smart transcription switch does anything here: the
        /// service has its own filler-removing mode.
        public var supportsSmart: Bool {
            switch self {
            case .gemini, .microsoft, .elevenLabs, .xai: return true
            case .meta, .openAI, .openRouter, .parakeet, .appleSpeech, .gguf, .tinyASR: return false
            }
        }
    }

    // Older versions interpret an unknown provider as Gemini. A deliberately
    // unresolvable local model keeps a downgrade offline.
    private static var usesTinyMarker: Bool { usesTinyMarker(in: defaults) }

    private static func usesTinyMarker(in defaults: UserDefaults) -> Bool {
        defaults.string(forKey: "ggufModel") == TranscriptionProvider.tinyASR.rawValue
    }

    /// What is saved as the service. A fresh install and a value this build
    /// cannot use both leave nothing to send audio to, but only the second is
    /// an error worth showing.
    public enum ServiceChoice: Equatable, Sendable {
        case unset
        case unavailable
        case chosen(TranscriptionProvider)
    }

    /// `hasLegacyKey`: a Gemini key saved before there was a choice of service
    /// is that choice. Asked only when nothing is stored, and never answered
    /// from the secret itself.
    static func serviceChoice(in defaults: UserDefaults, hasLegacyKey: @autoclosure () -> Bool) -> ServiceChoice {
        // UserDefaults.object(forKey:) is nil only when the key is absent
        // (Apple reference, checked 2026-12-31).
        let isStored = defaults.object(forKey: "transcriptionProvider") != nil
        let stored = defaults.string(forKey: "transcriptionProvider")
        if usesTinyMarker(in: defaults) {
            return stored == TranscriptionProvider.gguf.rawValue ? .chosen(.tinyASR) : .unavailable
        }
        if isStored, stored == nil { return .unavailable }
        return onboardingProvider(stored: stored, hasLegacyKey: hasLegacyKey()).map { .chosen($0) }
            ?? (isStored ? .unavailable : .unset)
    }

    public var serviceChoice: ServiceChoice {
        // A key another build saved can't be read, but someone did choose
        // Gemini: ask for the key again rather than for a service.
        Self.serviceChoice(
            in: Self.defaults, hasLegacyKey: KeychainStore.hasAPIKey || KeychainStore.isSavedKeyUnreadable
        )
    }

    /// The picker's reading of the choice: Gemini until something is stored,
    /// nil for a value this build cannot use. Not permission to send audio;
    /// that is `chosenProvider()`.
    public var selectedProvider: TranscriptionProvider? {
        guard case .chosen(let provider) = Self.serviceChoice(in: Self.defaults, hasLegacyKey: true) else { return nil }
        return provider
    }

    /// Picker fallback only. Capture and background work require a real choice.
    public var transcriptionProvider: TranscriptionProvider { selectedProvider ?? .gemini }

    /// The service the user really chose. The fallback provider is not a
    /// user's choice. An existing Gemini key can predate the preference.
    public var onboardingProvider: TranscriptionProvider? {
        guard case .chosen(let provider) = serviceChoice else { return nil }
        return provider
    }

    /// The one answer the shipping app gives to recording, Retry, recovery and
    /// the queue. nil means none of them may start.
    public static func chosenProvider() -> TranscriptionProvider? { SettingsStore().onboardingProvider }

    static func onboardingProvider(stored: String?, hasLegacyKey: @autoclosure () -> Bool) -> TranscriptionProvider? {
        if let stored { return TranscriptionProvider(rawValue: stored) }
        return hasLegacyKey() ? .gemini : nil
    }

    public func setTranscriptionProvider(_ provider: TranscriptionProvider) {
        let defaults = Self.defaults
        if provider == .tinyASR {
            if !Self.usesTinyMarker {
                defaults.set(defaults.string(forKey: "ggufModel"), forKey: "previousGGUFModel")
                defaults.set(provider.rawValue, forKey: "ggufModel")
            }
            defaults.set(TranscriptionProvider.gguf.rawValue, forKey: "transcriptionProvider")
        } else {
            defaults.set(provider.rawValue, forKey: "transcriptionProvider")
            if Self.usesTinyMarker {
                defaults.set(defaults.string(forKey: "previousGGUFModel"), forKey: "ggufModel")
                defaults.removeObject(forKey: "previousGGUFModel")
            }
        }
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "transcriptionProvider")
    }

    /// Whether a dictation could be transcribed now. `isProviderReady` alone
    /// answers for the key or the download, so that a saved key still counts as
    /// saved while the model pinned beside it cannot be used.
    public func canTranscribe(
        with provider: TranscriptionProvider, appleSpeechReady: Bool = AppleSpeech.isAvailable
    ) -> Bool {
        provider.modelProblem == nil && isProviderReady(provider, appleSpeechReady: appleSpeechReady)
    }

    /// What a service is set to use, compared to tell a change from a repeat.
    func configuration(of provider: TranscriptionProvider) -> String {
        switch provider {
        case .gemini:
            let config = geminiConfig
            return "\(config.endpoint.absoluteString) \(config.transcribeModel) \(geminiLiveModelOverride ?? LiveSetup.defaultModel)"
        case .microsoft:
            return "\(microsoftResource.lowercased()) \(modelOverride(for: provider) ?? "") \(microsoftStreamingDeployment)"
        case .openRouter: return OpenRouter.model
        case .parakeet: return parakeetVariant.rawValue
        case .appleSpeech: return (appleSpeechLocale ?? .current).identifier(.bcp47)
        case .gguf: return ggufModel?.id ?? ""
        case .tinyASR: return tinyASRSelection?.modelID ?? ""
        case .meta, .elevenLabs, .openAI, .xai: return modelOverride(for: provider) ?? ""
        }
    }

    /// Whether `provider` has the key or the download it needs.
    /// `appleSpeechReady` defaults to the synchronous hardware availability check;
    /// callers that have already queried asset installation can pass that result.
    public func isProviderReady(
        _ provider: TranscriptionProvider,
        appleSpeechReady: Bool = AppleSpeech.isAvailable
    ) -> Bool {
        switch provider {
        case .parakeet: return ParakeetModel.isInstalled
        case .appleSpeech: return appleSpeechReady
        case .gguf: return ggufModel.map(GGUFCatalog.isInstalled) ?? false
        case .tinyASR:
            guard TinyASRRuntime.isAvailable, let choice = tinyASRSelection else { return false }
            return TinyASRCatalog.isInstalled(choice.pack)
        case .microsoft:
            return KeychainStore.hasKey(.microsoft) && Microsoft.resourceNameProblem(microsoftResource) == nil
        case .gemini, .meta, .elevenLabs, .openAI, .xai, .openRouter:
            return provider.keychainAccount.map(KeychainStore.hasKey) ?? false
        }
    }

    /// Whether the currently selected transcription service is ready to run.
    public var hasTranscriptionKey: Bool { selectedProvider.map { isProviderReady($0) } ?? false }

    /// Which Parakeet build runs on this Mac.
    public var parakeetVariant: ParakeetVariant { Self.rawEnum("parakeetVariant", default: .v3) }
    public func setParakeetVariant(_ variant: ParakeetVariant) { Self.set(variant.rawValue, forKey: "parakeetVariant") }

    /// Azure resource name serving MAI-Transcribe (not a secret; key is in Keychain).
    public var microsoftResource: String { Self.defaults.string(forKey: "microsoftResource") ?? "" }
    /// `notify: false` leaves the announcement to a caller still storing the
    /// key that belongs with this resource (`CredentialSave`).
    public func setMicrosoftResource(_ name: String, notify: Bool = true) {
        let resource = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard resource != microsoftResource else { return }
        // Azure keys belong to a resource (Microsoft Learn, Authenticate requests,
        // checked 2026-12-27). Correcting a valid but wrong name can fix auth.
        let ready = transcriptionProvider == .microsoft && Microsoft.resourceNameProblem(resource) == nil
        Self.defaults.set(resource, forKey: "microsoftResource")
        guard notify else { return }
        NotificationCenter.default.post(name: .gtSettingDidChange, object: ready ? "microsoftResourceReady" : "microsoftResource")
    }

    /// Foundry deployment name of MAI-Transcribe-2-Streaming, for Live.
    public var microsoftStreamingDeployment: String {
        Self.trimmed(Self.defaults.string(forKey: "microsoftStreamingDeployment"))
            ?? Microsoft.defaultStreamingDeployment
    }
    public func setMicrosoftStreamingDeployment(_ name: String) {
        Self.set(name.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "microsoftStreamingDeployment")
    }

    // Raw override values for the Settings UI — panes must not duplicate defaults keys.
    public var endpointOverride: String? { Self.defaults.string(forKey: "endpointOverride") }
    public var geminiLiveModelOverride: String? { Self.defaults.string(forKey: "geminiLiveModelOverride") }
    public func setGeminiLiveModelOverride(_ raw: String?) { Self.set(raw, forKey: "geminiLiveModelOverride") }
    public var transcribeModelOverride: String? { Self.defaults.string(forKey: "transcribeModelOverride") }

    public func setEndpointOverride(_ raw: String?) { Self.set(raw, forKey: "endpointOverride") }
    public func setTranscribeModelOverride(_ raw: String?) { Self.set(raw, forKey: "transcribeModelOverride") }

    /// The model a service transcribes with, when the user pinned one in Advanced.
    public func modelOverride(for provider: TranscriptionProvider) -> String? {
        switch provider {
        case .gemini:
            return transcribeModelOverride
        case let local where local.isOnDevice:
            return nil
        default:
            guard let raw = Self.trimmed(Self.defaults.string(forKey: Self.modelOverrideKey(provider))),
                  (provider == .openRouter ? OpenRouter.modelProblem(raw) : GeminiConfig.modelOverrideProblem(raw)) == nil else { return nil }
            return raw
        }
    }

    /// Why a typed model can't be pinned for this service, or nil if it can.
    public static func modelOverrideProblem(_ raw: String, for provider: TranscriptionProvider) -> String? {
        guard provider == .openRouter else { return GeminiConfig.modelOverrideProblem(raw) }
        if OpenRouter.isBatchOnly(raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return "Choose a synchronous transcription model. Batch models cannot transcribe a dictation."
        }
        return OpenRouter.modelProblem(raw)
    }

    public func setModelOverride(_ raw: String?, for provider: TranscriptionProvider) {
        let value = Self.trimmed(raw)
        switch provider {
        case .gemini: setTranscribeModelOverride(value)
        case let local where local.isOnDevice: return
        default: Self.set(value, forKey: Self.modelOverrideKey(provider))
        }
    }

    public static func modelOverrideKey(_ provider: TranscriptionProvider) -> String {
        "modelOverride.\(provider.rawValue)"
    }

    /// Days to keep audio files (transcripts are kept until deleted). 0 = forever.
    public var audioRetentionDays: Int { Self.defaults.object(forKey: "audioRetentionDays") as? Int ?? 7 }
    public func setAudioRetentionDays(_ days: Int) { Self.set(days, forKey: "audioRetentionDays") }
}
