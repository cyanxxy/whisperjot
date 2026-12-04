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

    /// Single source of truth for endpoint-override validity — the Settings UI
    /// warning and the effective config MUST use the same predicate, or one of
    /// them lies about which endpoint is in use.
    public static func usableEndpointURL(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            return nil
        }
        return url
    }

    /// True once the user finished onboarding — a deliberate "I'll add it later"
    /// must not re-trap them in the wizard every launch.
    public var hasCompletedOnboarding: Bool {
        Self.defaults.bool(forKey: "hasCompletedOnboarding")
    }

    public func setHasCompletedOnboarding(_ done: Bool) {
        Self.set(done, forKey: "hasCompletedOnboarding")
    }

    public var geminiConfig: GeminiConfig {
        var config = GeminiConfig()
        if let url = Self.usableEndpointURL(Self.defaults.string(forKey: "endpointOverride")) {
            config.endpoint = url
        }
        if let model = Self.defaults.string(forKey: "transcribeModelOverride"), !model.isEmpty {
            config.transcribeModel = model
        }
        if let model = Self.defaults.string(forKey: "cleanupModelOverride"), !model.isEmpty {
            config.cleanupModel = model
        }
        return config
    }

    /// Double-tap the dictation key to lock hands-free. OFF by default: firm taps
    /// routinely exceed the hold threshold, misreading tap-tap as hold→finalize
    /// (dogfood). The timing-free gesture is Space-while-holding.
    public var doubleTapLockEnabled: Bool {
        Self.defaults.object(forKey: "doubleTapLock") as? Bool ?? false
    }

    public func setDoubleTapLock(_ enabled: Bool) {
        Self.set(enabled, forKey: "doubleTapLock")
    }

    /// Show the resting dot at the bottom of the screen when idle. Off = the pill
    /// only appears while dictating.
    public var showIdleIndicator: Bool {
        Self.defaults.object(forKey: "showIdleIndicator") as? Bool ?? true
    }

    public func setShowIdleIndicator(_ show: Bool) {
        Self.set(show, forKey: "showIdleIndicator")
    }

    public var soundsEnabled: Bool {
        Self.defaults.object(forKey: "soundsEnabled") as? Bool ?? true
    }

    public func setSoundsEnabled(_ enabled: Bool) {
        Self.set(enabled, forKey: "soundsEnabled")
    }

    public var hotkeyKey: HotkeyKey {
        (Self.defaults.string(forKey: "hotkeyKey")).flatMap(HotkeyKey.init(rawValue:)) ?? .fn
    }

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
        FormattingPolicy(
            nativeSmart: Self.defaults.object(forKey: "smartTranscription") as? Bool ?? true,
            cleanupPass: Self.defaults.object(forKey: "smartCleanupPass") as? Bool ?? false
        )
    }

    /// Native `mode: "smart"` — the default transcription path.
    public var smartTranscriptionEnabled: Bool {
        Self.defaults.object(forKey: "smartTranscription") as? Bool ?? true
    }

    public func setSmartTranscription(_ enabled: Bool) {
        Self.set(enabled, forKey: "smartTranscription")
    }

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

    /// Gemini unless the user picks otherwise: the choice trades quality for
    /// privacy, so it is theirs to make, and a stored Gemini key says nothing
    /// about which they want.
    public var toneModel: ToneModel {
        Self.defaults.string(forKey: "toneModel").flatMap(ToneModel.init(rawValue:)) ?? .gemini
    }

    public func setToneModel(_ model: ToneModel) {
        Self.set(model.rawValue, forKey: "toneModel")
    }

    /// The opt-in second pass through the cleanup model — this is what carries
    /// per-app tone. Off by default: it costs a round trip and sends the
    /// transcript text a second time.
    public var smartCleanupPassEnabled: Bool {
        Self.defaults.object(forKey: "smartCleanupPass") as? Bool ?? false
    }

    public func setSmartCleanupPass(_ enabled: Bool) {
        if enabled {
            // A deliberate re-enable is a clean slate. This moved here with the
            // gate counter: auto-degrade now switches THIS flag off, so leaving
            // the clear on setSmartFormatting would resurrect the bug where one
            // stale trip inside the old 24h window instantly re-degrades.
            Self.defaults.removeObject(forKey: "gateTrips")
        }
        Self.set(enabled, forKey: "smartCleanupPass")
    }

    /// Escape hatch back to the pre-native-smart transport.
    ///
    /// `/v1beta/interactions` is days old. For the cost of one settings row, a
    /// server-side regression in smart mode becomes something a user can switch
    /// off rather than something that needs a hotfix release. Smart formatting is
    /// unavailable on the legacy endpoint (`mode` returns an empty transcript
    /// there), so this necessarily means verbatim + the optional tone pass.
    /// Remove once native smart has a clean dogfood run.
    public var usesLegacyTranscribeEndpoint: Bool {
        Self.defaults.bool(forKey: "legacyTranscribeEndpoint")
    }

    public func setLegacyTranscribeEndpoint(_ enabled: Bool) {
        Self.set(enabled, forKey: "legacyTranscribeEndpoint")
    }

    public func setHotkeyKey(_ key: HotkeyKey) {
        Self.set(key.rawValue, forKey: "hotkeyKey")
    }

    /// Experimental: judge speech RELATIVE to the room instead of against fixed
    /// thresholds that assume a quiet one, and (once probed) let macOS suppress
    /// background voices. Off by default until dogfood data earns the flip.
    ///
    /// One key gates every behaviour in the noise work, so there is exactly one
    /// thing to turn on, one thing to turn off, and one thing to flip when the
    /// numbers are in. The measurements it would act on are recorded either way —
    /// `NoiseFloorEstimator` runs unconditionally.
    public var experimentalNoiseHandling: Bool {
        Self.defaults.bool(forKey: "experimentalNoiseHandling")
    }

    public func setExperimentalNoiseHandling(_ enabled: Bool) {
        Self.set(enabled, forKey: "experimentalNoiseHandling")
    }

    /// Experimental: when the words have to be pasted, put them on the
    /// clipboard as a promise and wait to see it read (`PasteInserter`).
    ///
    /// Off by default because the two things it changes are both visible and
    /// neither has been lived with yet: a paste that no app took now ends as
    /// "Copied — press ⌘V" with the words left on the clipboard, a second
    /// after the key-up, where it used to be reported as inserted; and an app
    /// that takes longer than that second to read the clipboard gets the same
    /// ending, with its paste then landing anyway.
    public var pasteWaitsForRead: Bool {
        Self.defaults.bool(forKey: "pasteWaitsForRead")
    }

    public func setPasteWaitsForRead(_ enabled: Bool) {
        Self.set(enabled, forKey: "pasteWaitsForRead")
    }

    /// Press Return once the words are in, so a chat message or a prompt is
    /// sent without reaching for the keyboard (`InsertionCoordinator`).
    ///
    /// Off by default: Return is the one keystroke here that cannot be taken
    /// back. It also checks every paste the way `pasteWaitsForRead` does,
    /// because a Return after a paste no app took would send the message
    /// without the words.
    public var submitsAfterInsert: Bool {
        Self.defaults.bool(forKey: "submitsAfterInsert")
    }

    public func setSubmitsAfterInsert(_ enabled: Bool) {
        Self.set(enabled, forKey: "submitsAfterInsert")
    }

    /// Which GGUF model transcribes, when that service is chosen. An id
    /// this build does not know (a downgrade, or a model we dropped) reads as
    /// nothing chosen rather than failing a dictation.
    public var ggufModel: GGUFCatalog.Artifact? {
        Self.defaults.string(forKey: "ggufModel").flatMap(GGUFCatalog.artifact(id:))
    }

    public func setGGUFModel(_ id: String?) {
        Self.set(id, forKey: "ggufModel")
    }

    /// Let the Dictionary bias Parakeet's decoder, not just correct its
    /// output. OFF by default for two reasons, both in
    /// `ParakeetVocabulary`'s notes: it needs a second model downloaded, and
    /// it decodes the clip on a different path (overlapping windows), so the
    /// default stays exactly what shipped.
    public var parakeetVocabularyBoosting: Bool {
        Self.defaults.bool(forKey: "parakeetVocabularyBoosting")
    }

    public func setParakeetVocabularyBoosting(_ enabled: Bool) {
        Self.set(enabled, forKey: "parakeetVocabularyBoosting")
    }

    /// Give the loaded on-device model back when nothing has used it for a
    /// while. OFF by default, and deliberately: a reload costs seconds (the
    /// first one on a Mac, minutes), so this trades the next dictation's
    /// latency for a few hundred megabytes. Worth it on a small Mac, wrong as
    /// a default.
    public var unloadLocalModelWhenIdle: Bool {
        Self.defaults.bool(forKey: "unloadLocalModelWhenIdle")
    }

    public func setUnloadLocalModelWhenIdle(_ enabled: Bool) {
        Self.set(enabled, forKey: "unloadLocalModelWhenIdle")
    }

    /// How long the model may sit unused before it is given back. Clamped to
    /// 5 minutes at the low end: anything shorter and an ordinary pause
    /// between dictations starts paying for a reload.
    public var localModelIdleMinutes: Int {
        let stored = Self.defaults.object(forKey: "localModelIdleMinutes") as? Int ?? 15
        return max(5, min(stored, 240))
    }

    public func setLocalModelIdleMinutes(_ minutes: Int) {
        Self.set(max(5, min(minutes, 240)), forKey: "localModelIdleMinutes")
    }

    /// Which language Apple Speech transcribes in. Unset means the Mac's own
    /// language, resolved through Apple's locale equivalence
    /// (`AppleSpeech.resolvedLocale`), so most people never choose one.
    public var appleSpeechLocale: Locale? {
        Self.defaults.string(forKey: "appleSpeechLocale").map(Locale.init(identifier:))
    }

    public func setAppleSpeechLocale(_ locale: Locale?) {
        Self.set(locale?.identifier(.bcp47), forKey: "appleSpeechLocale")
    }

    /// Run the on-device speech detector before transcribing, on every
    /// service. ON by default: a capture with no speech in it has nothing to
    /// transcribe, and sending it only buys an invented sentence. Entirely
    /// local, and it fails open — a detector that is missing or broken gates
    /// nothing (`SileroSpeechDetector`).
    public var speechGate: Bool {
        Self.defaults.object(forKey: "speechGate") as? Bool ?? true
    }

    public func setSpeechGate(_ enabled: Bool) {
        Self.set(enabled, forKey: "speechGate")
    }

    /// Stream audio as it is captured and show words as they are spoken,
    /// instead of transcribing the clip at key-up.
    ///
    /// Experimental and off by default. It is a genuinely different transport
    /// with a genuinely different failure surface — a socket can die
    /// mid-sentence where an upload either succeeds or does not, and a local
    /// decoder can fall behind the microphone — so it earns its way on by
    /// dogfooding, not by being the new default.
    ///
    /// Turning this on never risks words. The CAF is written exactly as
    /// before, and a live stream that ends any way other than cleanly is
    /// discarded in favour of transcribing that file.
    public var liveTranscription: Bool {
        Self.defaults.bool(forKey: "liveTranscription")
    }

    public func setLiveTranscription(_ enabled: Bool) {
        Self.set(enabled, forKey: "liveTranscription")
    }

    /// Learn dictionary words from the user's own fixes (§4.3): ~10s after an
    /// insertion, re-read only the inserted range ± 20 chars and diff it. ON by
    /// default per spec — it is entirely local, and the only thing that ever
    /// leaves the Mac is a learned term riding in future dictation vocabulary,
    /// exactly as a typed dictionary entry does.
    public var learnFromEdits: Bool {
        Self.defaults.object(forKey: "learnFromEdits") as? Bool ?? true
    }

    public func setLearnFromEdits(_ enabled: Bool) {
        Self.set(enabled, forKey: "learnFromEdits")
    }

    /// Names and terms from the window being dictated into, sent with that one
    /// dictation as vocabulary hints. Off by default: unlike the Dictionary, it
    /// reads text the user didn't write for this app, and the terms go to the
    /// transcription service.
    public var useScreenContext: Bool {
        Self.defaults.bool(forKey: "useScreenContext")
    }

    public func setUseScreenContext(_ enabled: Bool) {
        Self.set(enabled, forKey: "useScreenContext")
    }

    /// Live streams to the chosen service's own streaming API, so it runs only
    /// where that exists. On Gemini it also needs the interactions-era
    /// transport: the legacy escape hatch is a different endpoint entirely, and
    /// rather than let the two contradict each other silently, the hatch wins.
    public var liveTranscriptionActive: Bool {
        guard liveTranscription, transcriptionProvider.supportsLive else { return false }
        return transcriptionProvider != .gemini || !usesLegacyTranscribeEndpoint
    }

    /// Which service turns the recording into text.
    public enum TranscriptionProvider: String, Sendable, CaseIterable {
        /// Gemini 3.5 Transcribe — the product, and the default.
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
            case .gemini: return "Gemini 3.5 Transcribe"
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

    /// An unknown stored value (a newer build's provider) reads as Gemini, so a
    /// downgrade never leaves dictation pointed at nothing.
    public var transcriptionProvider: TranscriptionProvider {
        Self.defaults.string(forKey: "transcriptionProvider").flatMap(TranscriptionProvider.init(rawValue:)) ?? .gemini
    }

    public func setTranscriptionProvider(_ provider: TranscriptionProvider) {
        Self.set(provider.rawValue, forKey: "transcriptionProvider")
    }

    /// Whether the service dictation will use is ready: its key is stored, or
    /// for an on-device model, that model is here. Every "is this app set up?"
    /// question asks this — the menu-bar nudge, whether onboarding reopens,
    /// and whether the engine is activated when setup completes — so it has to
    /// ask about the service that is actually selected.
    ///
    /// It used to answer `ParakeetModel.isInstalled` for every service with no
    /// Keychain item, which told an Apple Speech user the app was not set up
    /// because a model they had never chosen was not downloaded, and left the
    /// dictation key inactive on the "I'll add it later" path.
    public var hasTranscriptionKey: Bool {
        switch transcriptionProvider {
        case .parakeet:
            return ParakeetModel.isInstalled
        case .appleSpeech:
            // Whether the language is installed is an async question, and this
            // one is asked while activating the engine. The hardware check is
            // the part that can be answered here; a language that is missing
            // fails one dictation with the recording kept and a notice saying
            // so, which is the same promise the other local engines make.
            return AppleSpeech.isAvailable
        case .gguf:
            return ggufModel.map(GGUFCatalog.isInstalled) ?? false
        // Listed rather than defaulted: a new service must decide what "ready"
        // means here instead of inheriting a Keychain lookup it may not use.
        case .gemini, .meta, .microsoft, .elevenLabs, .openAI, .xai, .openRouter:
            return transcriptionProvider.keychainAccount.map(KeychainStore.hasKey) ?? false
        }
    }

    /// Which Parakeet build runs on this Mac. An unknown stored value reads as
    /// the original v3.
    public var parakeetVariant: ParakeetVariant {
        Self.defaults.string(forKey: "parakeetVariant").flatMap(ParakeetVariant.init(rawValue:)) ?? .v3
    }

    public func setParakeetVariant(_ variant: ParakeetVariant) {
        Self.set(variant.rawValue, forKey: "parakeetVariant")
    }

    /// The Azure resource that serves MAI-Transcribe — its name, which both
    /// endpoints are built from. Not a secret; the key is in the Keychain.
    public var microsoftResource: String {
        Self.defaults.string(forKey: "microsoftResource") ?? ""
    }

    public func setMicrosoftResource(_ name: String) {
        Self.set(name.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "microsoftResource")
    }

    /// The Foundry deployment name of MAI-Transcribe-2-Streaming, for Live.
    public var microsoftStreamingDeployment: String {
        let stored = Self.defaults.string(forKey: "microsoftStreamingDeployment")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.flatMap { $0.isEmpty ? nil : $0 } ?? Microsoft.defaultStreamingDeployment
    }

    public func setMicrosoftStreamingDeployment(_ name: String) {
        Self.set(name.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "microsoftStreamingDeployment")
    }

    // Raw override values for the Settings UI — panes must not duplicate the
    // defaults keys (a rename would silently desync display from effect).
    public var endpointOverride: String? { Self.defaults.string(forKey: "endpointOverride") }
    public var transcribeModelOverride: String? { Self.defaults.string(forKey: "transcribeModelOverride") }
    public var cleanupModelOverride: String? { Self.defaults.string(forKey: "cleanupModelOverride") }

    public func setEndpointOverride(_ raw: String?) {
        Self.set(raw, forKey: "endpointOverride")
    }

    public func setTranscribeModelOverride(_ raw: String?) {
        Self.set(raw, forKey: "transcribeModelOverride")
    }

    public func setCleanupModelOverride(_ raw: String?) {
        Self.set(raw, forKey: "cleanupModelOverride")
    }

    /// The model a service transcribes with, when the user pinned one in
    /// Advanced (a vendor renamed or shipped a model). Gemini's is the
    /// existing transcription-model override; an on-device model has none,
    /// since it is picked in Transcription and no name is sent anywhere. A
    /// malformed stored value reads as no override.
    public func modelOverride(for provider: TranscriptionProvider) -> String? {
        switch provider {
        case .gemini:
            return transcribeModelOverride
        case let local where local.isOnDevice:
            // Nothing is sent, so there is no model name to pin: Parakeet's
            // variant, GGUF's catalog entry and Apple Speech's language are
            // all picked in Transcription. Only the cloud engines read this,
            // so storing one here would be a value nothing ever reads.
            return nil
        default:
            let raw = Self.defaults.string(forKey: Self.modelOverrideKey(provider))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let raw, !raw.isEmpty, Self.modelOverrideProblem(raw, for: provider) == nil else { return nil }
            return raw
        }
    }

    /// Why a typed model can't be pinned for this service, or nil if it can.
    /// OpenRouter's names carry a vendor (`openai/whisper-1`); every other
    /// service's are a bare name that may be spliced into a request path.
    public static func modelOverrideProblem(_ raw: String, for provider: TranscriptionProvider) -> String? {
        provider == .openRouter ? OpenRouter.modelProblem(raw) : GeminiConfig.modelOverrideProblem(raw)
    }

    public func setModelOverride(_ raw: String?, for provider: TranscriptionProvider) {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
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
    public var audioRetentionDays: Int {
        Self.defaults.object(forKey: "audioRetentionDays") as? Int ?? 7
    }

    public func setAudioRetentionDays(_ days: Int) {
        Self.set(days, forKey: "audioRetentionDays")
    }

    /// Auto-degrade bookkeeping (F11): ≥3 gate trips in 24h ⇒ verbatim by default.
    public func recordGateTrip(now: Date = Date()) -> Int {
        var trips = (Self.defaults.array(forKey: "gateTrips") as? [Date]) ?? []
        trips = trips.filter { now.timeIntervalSince($0) < 86_400 }
        trips.append(now)
        Self.defaults.set(trips, forKey: "gateTrips")
        return trips.count
    }
}
