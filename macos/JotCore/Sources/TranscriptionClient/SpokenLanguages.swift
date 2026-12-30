// Copyright 2026 Mansour Damanpak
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

/// The languages the user says they dictate in; empty means "work it out".
///
/// Two uses. A service that takes a language hint gets one. And an answer
/// written in a script none of them uses is a model that misheard: "no" came
/// back as the Bengali "না" on 2026-12-25 and was typed. Pinned by
/// `shared/vectors/spoken-languages.json`.
public struct SpokenLanguages: Equatable, Sendable {
    public static let automatic = SpokenLanguages([])

    /// ISO 639-1 preference codes. Gemini maps these onto its locale table.
    public let codes: [String]

    public init(_ codes: [String]) {
        self.codes = codes
    }

    // Gemini transcribe and live-transcribe locale tables, 2026-12-25.
    // Keep preferences portable. Use auto-detection for unlisted hints.
    private static let geminiTags = [
        "af": "af-ZA", "ar": "ar-EG", "az": "az-AZ", "be": "be-BY", "bg": "bg-BG",
        "bn": "bn-BD", "bs": "bs-BA", "ca": "ca-ES", "cs": "cs-CZ", "da": "da-DK",
        "de": "de-DE", "el": "el-GR", "en": "en-US", "es": "es-419", "et": "et-EE",
        "fa": "fa-IR", "fi": "fi-FI", "fr": "fr-FR", "gl": "gl-ES", "gu": "gu-IN",
        "he": "he-IL", "hi": "hi-IN", "hr": "hr-HR", "hu": "hu-HU", "hy": "hy-AM",
        "id": "id-ID", "is": "is-IS", "it": "it-IT", "ja": "ja-JP", "ka": "ka-GE",
        "kk": "kk-KZ", "kn": "kn-IN", "ko": "ko-KR", "lt": "lt-LT", "lv": "lv-LV",
        "mk": "mk-MK", "ml": "ml-IN", "mr": "mr-IN", "ms": "ms-MY", "mt": "mt-MT",
        "ne": "ne-NP", "nl": "nl-NL", "no": "nb-NO", "pa": "pa-IN", "pl": "pl-PL",
        "pt": "pt-BR", "ro": "ro-RO", "ru": "ru-RU", "sk": "sk-SK", "sl": "sl-SI",
        "sr": "sr-RS", "sv": "sv-SE", "sw": "sw-KE", "te": "te-IN", "th": "th-TH",
        "tl": "fil-PH", "tr": "tr-TR", "uk": "uk-UA", "vi": "vi-VN", "zh": "cmn-Hans-CN",
    ]

    static func geminiLocales(_ codes: [String]) -> [String] {
        codes.compactMap { geminiTags[$0] ?? (geminiTags.values.contains($0) ? $0 : nil) }
    }

    /// The form fields that tell a service the languages, from the vendors'
    /// references as of 2026-12-25. OpenAI takes a list (`languages[]`,
    /// gpt-transcribe). ElevenLabs (`language_code`), xAI and OpenRouter
    /// (`language`) take one, so someone who switches between two gets none:
    /// naming either would bend the other. ElevenLabs' second field for more
    /// has no documented multipart form. Microsoft holds the model to the one
    /// it is given, and Gemini has its own field (`GeminiClient`).
    func hintFields(for provider: SettingsStore.TranscriptionProvider) -> [(name: String, value: String)] {
        switch provider {
        case .openAI: return codes.map { ("languages[]", $0) }
        case .elevenLabs: return only.map { [("language_code", $0)] } ?? []
        case .xai, .openRouter: return only.map { [("language", $0)] } ?? []
        case .gemini, .meta, .microsoft, .parakeet, .appleSpeech, .gguf, .tinyASR: return []
        }
    }

    private var only: String? { codes.count == 1 ? codes[0] : nil }

    /// Sends with `hints`, and once more without them if they are refused: a
    /// code one service does not know must never cost a dictation.
    static func sending<Hints: Collection, Heard>(
        _ hints: Hints, none: Hints, _ send: (Hints) async throws -> Heard
    ) async throws -> Heard {
        do {
            return try await send(hints)
        } catch TranscriptionError.badRequest(let message) where !hints.isEmpty && !AudioLimits.isLimitMessage(message) {
            Log.transcription.error("rejected with a language hint (\(message, privacy: .private)) — retrying without it")
            return try await send(none)
        }
    }

    // MARK: - Plausibility

    /// Whether someone speaking these languages could have said `text`: false
    /// only when it has letters and every one is in a script that none of them
    /// is written in. Latin always counts, because names and technical words
    /// come out in it whatever the language around them.
    public func couldHaveWritten(_ text: String) -> Bool {
        let scripts = codes.map { code in Self.catalog.first { $0.code == code }?.script }
        guard !scripts.isEmpty, !scripts.contains(nil) else { return true }
        let ranges = scripts.compactMap { $0 }.flatMap(\.ranges)
        var hasLetters = false
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            hasLetters = true
            if Self.latin.contains(where: { $0.contains(scalar.value) }) || ranges.contains(where: { $0.contains(scalar.value) }) {
                return true
            }
        }
        return !hasLetters
    }

    /// Letters no script test should trip on: Latin and its accents, and the
    /// full-width forms.
    private static let latin: [ClosedRange<UInt32>] = [0x0041...0x024F, 0x1E00...0x1EFF, 0xFF21...0xFF5A]

    // MARK: - The languages offered

    public struct Language: Equatable, Sendable, Identifiable {
        public let code: String
        let script: Script
        public var id: String { code }

        /// In the user's own language: "Persian", "Persisch".
        public var name: String { Locale.current.localizedString(forLanguageCode: code) ?? code }
    }

    enum Script: String, Sendable, CaseIterable {
        case latin, arabic, armenian, bengali, chinese, cyrillic, devanagari, georgian, greek, gujarati, gurmukhi
        case hebrew, japanese, kannada, korean, malayalam, sinhala, tamil, telugu, thai

        /// The Unicode blocks its letters are in.
        var ranges: [ClosedRange<UInt32>] {
            switch self {
            case .latin: return []
            case .arabic: return [0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF]
            case .armenian: return [0x0530...0x058F]
            case .bengali: return [0x0980...0x09FF]
            case .chinese: return [0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3134F]
            case .cyrillic: return [0x0400...0x052F, 0x1C80...0x1C8F, 0x2DE0...0x2DFF, 0xA640...0xA69F]
            case .devanagari: return [0x0900...0x097F, 0xA8E0...0xA8FF]
            case .georgian: return [0x10A0...0x10FF, 0x1C90...0x1CBF, 0x2D00...0x2D2F]
            case .greek: return [0x0370...0x03FF, 0x1F00...0x1FFF]
            case .gujarati: return [0x0A80...0x0AFF]
            case .gurmukhi: return [0x0A00...0x0A7F]
            case .hebrew: return [0x0590...0x05FF, 0xFB1D...0xFB4F]
            case .japanese: return [0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F] + Script.chinese.ranges
            case .kannada: return [0x0C80...0x0CFF]
            case .korean: return [0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF] + Script.chinese.ranges
            case .malayalam: return [0x0D00...0x0D7F]
            case .sinhala: return [0x0D80...0x0DFF]
            case .tamil: return [0x0B80...0x0BFF]
            case .telugu: return [0x0C00...0x0C7F]
            case .thai: return [0x0E00...0x0E7F]
            }
        }
    }

    /// The languages the services here have in common, by code.
    public static let catalog: [Language] = {
        let written: [(Script, String)] = [
            (.latin, "af az bs ca cs cy da de en es et fi fr gl hr hu id "
                + "is it lt lv ms mt nl no pl pt ro sk sl sv sw tl tr vi"),
            (.arabic, "ar fa ur"),
            (.cyrillic, "be bg kk mk ru sr uk"),
            (.bengali, "bn"),
            (.greek, "el"),
            (.gujarati, "gu"),
            (.hebrew, "he"),
            (.devanagari, "hi mr ne"),
            (.armenian, "hy"),
            (.japanese, "ja"),
            (.georgian, "ka"),
            (.kannada, "kn"),
            (.korean, "ko"),
            (.malayalam, "ml"),
            (.gurmukhi, "pa"),
            (.sinhala, "si"),
            (.tamil, "ta"),
            (.telugu, "te"),
            (.thai, "th"),
            (.chinese, "zh"),
        ]
        return written
            .flatMap { script, codes in codes.split(separator: " ").map { Language(code: String($0), script: script) } }
            .sorted { $0.code < $1.code }
    }()

    // MARK: - What an on-device model cannot hear

    /// NVIDIA's model card for parakeet-tdt-0.6b-v3 (read 2026-12-25).
    static let parakeet: Set<String> = [
        "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it", "lt", "lv", "mt", "nl", "pl",
        "pt", "ro", "ru", "sk", "sl", "sv", "uk",
    ]

    /// The languages here that `provider` has no model for, so Settings can
    /// say it before a dictation does. Gemini lists only a subset.
    public func unheard(by provider: SettingsStore.TranscriptionProvider, gguf: GGUFCatalog.Artifact? = nil) -> [Language] {
        let covered: Set<String>
        switch provider {
        case .parakeet: covered = Self.parakeet
        case .tinyASR: return [] // Has its own explicit language picker.
        case .gguf: covered = Set(gguf?.languages ?? [])
        case .gemini: covered = Set(Self.geminiTags.keys)
        case .meta, .microsoft, .elevenLabs, .openAI, .xai, .openRouter, .appleSpeech: covered = []
        }
        guard !covered.isEmpty else { return [] }
        return Self.catalog.filter { codes.contains($0.code) && !covered.contains($0.code) }
    }
}
