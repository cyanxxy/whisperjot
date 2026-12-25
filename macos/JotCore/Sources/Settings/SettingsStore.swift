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
    /// next unrelated transition". (gateTrips bookkeeping is exempt: nothing
    /// renders it.)
    static let gtSettingDidChange = Notification.Name("com.ammaar.jot.setting-changed")

    /// Posted when the gate auto-disables the opt-in tone pass (3 trips in 24h)
    /// so the app can tell the user instead of silently dropping it. Native smart
    /// transcription is unaffected — the user loses an extra, not their words.
    static let gtSmartFormattingAutoDegraded = Notification.Name("com.ammaar.jot.auto-degraded")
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
        if let model = cleanupModelOverride, !model.isEmpty { config.cleanupModel = model }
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

    /// How a dictation gets formatted. Two independent flags rather than a
    /// three-valued enum, because all four combinations are meaningful — in
    /// particular (nativeSmart: false, cleanupPass: true) is the exact pipeline
    /// Jot shipped before native smart existed, and that is the configuration you
    /// want reachable if smart mode ever regresses server-side.
    public struct FormattingPolicy: Equatable, Sendable {
        public var nativeSmart: Bool
        public var cleanupPass: Bool

        public init(nativeSmart: Bool, cleanupPass: Bool) {
            self.nativeSmart = nativeSmart
            self.cleanupPass = cleanupPass
        }

        public var mode: GeminiClient.TranscriptionMode { nativeSmart ? .smart : .verbatim }
    }

    public var formattingPolicy: FormattingPolicy {
        FormattingPolicy(nativeSmart: smartTranscriptionEnabled, cleanupPass: smartCleanupPassEnabled)
    }

    /// Native `mode: "smart"` — the default transcription path.
    public var smartTranscriptionEnabled: Bool { Self.bool("smartTranscription", default: true) }
    public func setSmartTranscription(_ enabled: Bool) { Self.set(enabled, forKey: "smartTranscription") }

    /// Which model runs the tone pass over a word-for-word transcript.
    public enum ToneModel: String, Sendable, CaseIterable {
        /// Gemini, with the user's Gemini key: the transcript text is sent to it.
        case gemini
        /// Apple Intelligence on this Mac (`AppleIntelligenceRewriter`).
        /// Nothing is sent and no key is needed, and it is the weaker of the
        /// two: 31 of the 40 scored cases in `shared/eval/cleanup.json` on
        /// macOS 27.2 (2026-11-20), self-corrections the weakest at 2 of 5,
        /// and about 0.7 s for a short dictation against Gemini's 0.3 s.
        case onDevice
    }

    public var toneModel: ToneModel { Self.rawEnum("toneModel", default: .gemini) }
    public func setToneModel(_ model: ToneModel) { Self.set(model.rawValue, forKey: "toneModel") }

    /// Opt-in second pass through the cleanup model for per-app tone.
    public var smartCleanupPassEnabled: Bool { Self.bool("smartCleanupPass") }

    public func setSmartCleanupPass(_ enabled: Bool) {
        if enabled {
            // A deliberate re-enable clears the auto-degrade trip window.
            Self.defaults.removeObject(forKey: "gateTrips")
        }
        Self.set(enabled, forKey: "smartCleanupPass")
    }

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
    public func setGGUFModel(_ id: String?) { Self.set(id, forKey: "ggufModel") }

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
            case .parakeet, .appleSpeech, .gguf: return nil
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
            return allCases.filter { $0 == selected || $0 != .gguf || TranscribeNative.isAvailable }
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
            case .meta, .elevenLabs, .openAI, .openRouter, .appleSpeech, .gguf: return false
            }
        }

        /// Whether the Smart transcription switch does anything here: the
        /// service has its own filler-removing mode.
        public var supportsSmart: Bool {
            switch self {
            case .gemini, .microsoft, .elevenLabs, .xai: return true
            case .meta, .openAI, .openRouter, .parakeet, .appleSpeech, .gguf: return false
            }
        }
    }

    /// An unknown stored value (a newer build's provider) reads as Gemini.
    public var transcriptionProvider: TranscriptionProvider {
        Self.rawEnum("transcriptionProvider", default: .gemini)
    }

    public func setTranscriptionProvider(_ provider: TranscriptionProvider) {
        Self.set(provider.rawValue, forKey: "transcriptionProvider")
    }

    /// Whether `provider` is configured and ready to transcribe.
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
        case .microsoft:
            return KeychainStore.hasKey(.microsoft) && Microsoft.resourceNameProblem(microsoftResource) == nil
        case .gemini, .meta, .elevenLabs, .openAI, .xai, .openRouter:
            return provider.keychainAccount.map(KeychainStore.hasKey) ?? false
        }
    }

    /// Whether the currently selected transcription service is ready to run.
    public var hasTranscriptionKey: Bool { isProviderReady(transcriptionProvider) }

    /// Which Parakeet build runs on this Mac.
    public var parakeetVariant: ParakeetVariant { Self.rawEnum("parakeetVariant", default: .v3) }
    public func setParakeetVariant(_ variant: ParakeetVariant) { Self.set(variant.rawValue, forKey: "parakeetVariant") }

    /// Azure resource name serving MAI-Transcribe (not a secret; key is in Keychain).
    public var microsoftResource: String { Self.defaults.string(forKey: "microsoftResource") ?? "" }
    public func setMicrosoftResource(_ name: String) {
        Self.set(name.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "microsoftResource")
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
    public var transcribeModelOverride: String? { Self.defaults.string(forKey: "transcribeModelOverride") }
    public var cleanupModelOverride: String? { Self.defaults.string(forKey: "cleanupModelOverride") }

    public func setEndpointOverride(_ raw: String?) { Self.set(raw, forKey: "endpointOverride") }
    public func setTranscribeModelOverride(_ raw: String?) { Self.set(raw, forKey: "transcribeModelOverride") }
    public func setCleanupModelOverride(_ raw: String?) { Self.set(raw, forKey: "cleanupModelOverride") }

    /// The model a service transcribes with, when the user pinned one in Advanced.
    public func modelOverride(for provider: TranscriptionProvider) -> String? {
        switch provider {
        case .gemini:
            return transcribeModelOverride
        case let local where local.isOnDevice:
            return nil
        default:
            guard let raw = Self.trimmed(Self.defaults.string(forKey: Self.modelOverrideKey(provider))),
                  Self.modelOverrideProblem(raw, for: provider) == nil else { return nil }
            return raw
        }
    }

    /// Why a typed model can't be pinned for this service, or nil if it can.
    public static func modelOverrideProblem(_ raw: String, for provider: TranscriptionProvider) -> String? {
        provider == .openRouter ? OpenRouter.modelProblem(raw) : GeminiConfig.modelOverrideProblem(raw)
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

    /// Auto-degrade bookkeeping (F11): ≥3 gate trips in 24h ⇒ verbatim by default.
    public func recordGateTrip(now: Date = Date()) -> Int {
        var trips = (Self.defaults.array(forKey: "gateTrips") as? [Date]) ?? []
        trips = trips.filter { now.timeIntervalSince($0) < 86_400 }
        trips.append(now)
        Self.defaults.set(trips, forKey: "gateTrips")
        return trips.count
    }
}
