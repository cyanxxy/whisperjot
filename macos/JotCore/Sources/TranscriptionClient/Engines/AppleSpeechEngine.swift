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

import AVFoundation
import Foundation
import Speech

/// Apple's on-device speech recognition, through `SpeechAnalyzer` and
/// `DictationTranscriber` (the Speech framework's macOS 26 API, read from the
/// MacOSX27.2 SDK's `Speech.swiftinterface` on 2026-12-04; the shipped
/// surface is what these calls are pinned to, not the WWDC talk).
///
/// Why `DictationTranscriber` rather than `SpeechTranscriber`: Apple documents
/// `AnalysisContext.contextualStrings` for `DictationTranscriber` (up to ~100
/// short phrases), so using `DictationTranscriber` with `.longDictation`
/// actually biases the decoder towards the user's Dictionary while supporting
/// hold-to-dictate recordings with punctuation.
///
/// Why it is worth a second local model beside Parakeet: the assets belong to
/// the OS, so there is nothing for us to download, verify or keep up to date;
/// it covers locales Parakeet does not; and it takes the user's Dictionary as
/// a *bias on the decoder* (`AnalysisContext.contextualStrings`) instead of a
/// string replacement afterwards.
public enum AppleSpeech {
    public static let modelID = "apple-speech"

    /// Apple documents a cap of about 100 contextual phrases across tags for
    /// `AnalysisContext.contextualStrings` (read 2026-12-04). Dictionary order
    /// is preserved so starred/earlier terms survive the cap.
    public static let maxContextualStrings = 100

    /// Whether this Mac has the framework's on-device transcriber at all.
    /// `DictationTranscriber` has no synchronous `isAvailable` property;
    /// `SpeechTranscriber.isAvailable` reports the same hardware/OS support.
    public static var isAvailable: Bool { SpeechTranscriber.isAvailable }

    /// Normalizes and caps Dictionary keywords for `AnalysisContext.contextualStrings`:
    /// trimmed, non-empty, case-insensitively deduplicated in priority order,
    /// capped at `maxContextualStrings`.
    public static func contextualPhrases(from keywords: [String]) -> [String] {
        var seen = Set<String>()
        var phrases: [String] = []
        phrases.reserveCapacity(min(keywords.count, maxContextualStrings))
        for keyword in keywords {
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard seen.insert(trimmed.lowercased()).inserted else { continue }
            phrases.append(trimmed)
            if phrases.count == maxContextualStrings { break }
        }
        return phrases
    }

    /// The locale the framework will actually use for `requested`, through
    /// Apple's own equivalence (so `en_NL` resolves to `en-US`). nil when the
    /// language is not supported at all.
    ///
    /// Deliberately no fallback to English: a Mac set to a language Apple has
    /// no model for would then have its speech decoded as English, and an
    /// English model given German audio writes confident nonsense straight to
    /// the cursor. Nothing is worse than wrong words, so this refuses and
    /// Settings asks the user to pick a language it does have.
    public static func resolvedLocale(for requested: Locale = .current) async -> Locale? {
        await DictationTranscriber.supportedLocale(equivalentTo: requested)
    }

    public static func supportedLocales() async -> [Locale] {
        await DictationTranscriber.supportedLocales
    }

    public static func installedLocales() async -> [Locale] {
        await DictationTranscriber.installedLocales
    }

    /// Whether this locale's assets are on the Mac already.
    ///
    /// `installedLocales` is the authority, not `AssetInventory.status`:
    /// measured on macOS 27.2, a Mac with en-US listed in `installedLocales`
    /// (and transcribing with it) can still report `.supported` for a preset's
    /// modules. Reading status as "installed" here would refuse every dictation
    /// on a Mac that is ready to go.
    public static func isInstalled(_ locale: Locale) async -> Bool {
        let wanted = locale.identifier(.bcp47)
        return await DictationTranscriber.installedLocales
            .contains { $0.identifier(.bcp47) == wanted }
    }

    /// Match the engine’s effective language before advertising readiness.
    /// DictationTranscriber.supportedLocale(equivalentTo:) and installedLocales,
    /// Apple Speech, checked 2026-12-30.
    public static func languageReady(for requested: Locale) async -> Bool {
        await languageReady(for: requested, resolve: resolvedLocale, installed: isInstalled)
    }

    static func languageReady(
        for requested: Locale, resolve: (Locale) async -> Locale?, installed: (Locale) async -> Bool
    ) async -> Bool {
        guard let resolved = await resolve(requested), !Task.isCancelled else { return false }
        return await installed(resolved)
    }

    /// macOS finished, and the language is still not one it can transcribe.
    struct LanguageUnavailable: LocalizedError {
        var errorDescription: String? { "The language isn't ready yet. Try again in a moment." }
    }

    /// Downloads this locale's assets. Explicit, from Settings — never from
    /// the dictation path, where it would turn one hold into a silent
    /// several-hundred-megabyte download.
    public static func install(_ locale: Locale, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await install(locale, download: {
            // nil means the assets are already installed (Apple's
            // assetInstallationRequest(supporting:), checked 2026-12-31).
            guard let request = try await AssetInventory.assetInstallationRequest(
                supporting: [transcriber(locale)]
            ) else { return }
            let observation = progress.map { report in
                request.progress.observe(\.fractionCompleted, options: [.initial, .new]) { progress, _ in
                    report(progress.fractionCompleted)
                }
            }
            defer { observation?.invalidate() }
            try await request.downloadAndInstall()
        }, reserve: { await Reservations.shared.reserve(locale) }, installed: { await isInstalled(locale) })
    }

    /// Announces the language only once it can be used, whether or not there
    /// was anything to download: something else on the Mac may have fetched it.
    static func install(
        _ locale: Locale, download: @Sendable () async throws -> Void,
        reserve: @Sendable () async -> Void, installed: @Sendable () async -> Bool
    ) async throws {
        try await download()
        await reserve()
        guard await installed() else { throw LanguageUnavailable() }
        Log.transcription.info("Apple Speech has \(locale.identifier(.bcp47), privacy: .public)")
        await MainActor.run {
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "appleSpeechInstalled")
        }
    }

    static func transcriber(_ locale: Locale) -> DictationTranscriber {
        DictationTranscriber(locale: locale, preset: .longDictation)
    }

    /// `AssetInventory` keeps a small, fixed number of locales reserved
    /// (`maximumReservedLocales`) and an unreserved one can be reclaimed
    /// under disk pressure. One owner for those reservations, so repeatedly
    /// choosing the same locale does not spend the budget, and the oldest
    /// goes when the budget is full.
    actor Reservations {
        static let shared = Reservations()
        private var held: [Locale] = []

        func reserve(_ locale: Locale) async {
            guard !held.contains(locale) else { return }
            let budget = AssetInventory.maximumReservedLocales
            while held.count >= budget, budget > 0, let oldest = held.first {
                _ = await AssetInventory.release(reservedLocale: oldest)
                held.removeFirst()
            }
            do {
                if try await AssetInventory.reserve(locale: locale) {
                    held.append(locale)
                }
            } catch {
                // A reservation we could not take costs nothing now: the
                // assets are installed either way, and the OS reclaiming them
                // later shows up as a reinstall in Settings.
                Log.transcription.error(
                    "could not reserve \(locale.identifier(.bcp47), privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
}

/// Apple Speech as an engine.
public struct AppleSpeechEngine: TranscriptionEngine {
    private let locale: @Sendable () -> Locale?

    /// `locale` is read per dictation, so changing it in Settings applies to
    /// the next one. nil means "whatever the Mac's language resolves to".
    public init(locale: @escaping @Sendable () -> Locale? = { SettingsStore().appleSpeechLocale }) {
        self.locale = locale
    }

    public var modelID: String { AppleSpeech.modelID }
    public var answersTheSameTwice: Bool { true }
    var requestedLocale: Locale { locale() ?? .current }

    public func forRequest(context: DictationContext) -> Self {
        // Apple's DictationTranscriber takes a resolved locale. Keep the
        // language requested before setup suspended (reference 2026-12-31).
        let requested = context.appleSpeechLocale ?? requestedLocale
        return Self(locale: { requested })
    }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        guard AppleSpeech.isAvailable else {
            throw TranscriptionError.modelUnavailable(
                model: modelID, detail: "This Mac has no on-device speech model"
            )
        }
        guard let resolved = await AppleSpeech.resolvedLocale(for: requestedLocale) else {
            throw TranscriptionError.modelUnavailable(
                model: modelID, detail: "Apple Speech has no model for this language"
            )
        }
        guard await AppleSpeech.isInstalled(resolved) else {
            // Kept, not failed — the same promise the Parakeet path makes:
            // the recording waits in History for the download.
            throw TranscriptionError.modelUnavailable(
                model: modelID,
                detail: "Install the \(resolved.identifier(.bcp47)) model in Settings → Transcription"
            )
        }
        return try await LocalEngine.run(
            errorPrefix: "apple-speech", artifactLabel: "Apple Speech", deadline: deadline
        ) {
            EngineTranscript(text: try await Self.run(cafURL: cafURL, locale: resolved, keywords: keywords))
        }.text
    }

    private static func run(cafURL: URL, locale: Locale, keywords: [String]) async throws -> String {
        let started = ContinuousClock.now
        let transcriber = AppleSpeech.transcriber(locale)
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let phrases = AppleSpeech.contextualPhrases(from: keywords)
        if !phrases.isEmpty {
            // Real decoder-side biasing on DictationTranscriber, capped to
            // Apple's documented ~100-phrase budget.
            let context = AnalysisContext()
            context.contextualStrings = [.general: phrases]
            try await analyzer.setContext(context)
        }

        // Collecting starts before the audio is fed: the results sequence is
        // live, and it ends when the analyzer finishes.
        let collected = Task { try await collect(transcriber.results) }
        do {
            let file = try AVAudioFile(forReading: cafURL)
            _ = try await analyzer.analyzeSequence(from: file)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            collected.cancel()
            await analyzer.cancelAndFinishNow()
            throw TranscriptionError.localModel("apple-speech: \(error.localizedDescription)")
        }
        let text = try await collected.value
        Log.transcription.info(
            "Apple Speech (\(locale.identifier(.bcp47), privacy: .public)) in \(started.elapsedMilliseconds, privacy: .public) ms"
        )
        guard !text.isEmpty else { throw TranscriptionError.emptyTranscript }
        return text
    }

    /// Every finalized result, in the order the analyzer produced it.
    /// Volatile (in-progress) results are skipped: this path pastes once, at
    /// the end, so a partial would only risk duplicating a phrase.
    private static func collect(
        _ results: some AsyncSequence<DictationTranscriber.Result, any Error> & Sendable
    ) async throws -> String {
        var pieces: [String] = []
        for try await result in results where result.isFinal {
            pieces.append(String(result.text.characters))
        }
        return pieces.joined(separator: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
