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
import Synchronization

/// Transcribe in the selected mode, then apply local Dictionary rules.
public struct GeminiTranscriptionService: TranscriptionServicing {
    private let client: GeminiClient
    private let settings: SettingsStore

    public init(client: GeminiClient, settings: SettingsStore = SettingsStore()) {
        self.client = client
        self.settings = settings
    }

    public func transcribe(audioURL: URL, durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        return try await transcribe(parts: Self.inlineParts(audioURL), durationSeconds: durationSeconds, context: context)
    }

    func transcribe(parts: [Data], durationSeconds: Double, context: DictationContext) async throws -> TranscriptionResult {
        guard !parts.isEmpty else { throw TranscriptionError.emptyTranscript }
        let config = context.geminiConfig ?? settings.geminiConfig
        guard config.endpoint == settings.geminiConfig.endpoint else { throw TranscriptionError.retryManually }
        let isAuthorized: @Sendable () -> Bool = { context.geminiStillAuthorized }

        // Read once per dictation: a toggle flipped mid-flight must not change
        // the rules this transcript is being produced under.
        let vocabulary = Self.vocabularyPlan(screenTerms: context.screenTerms)
        let spoken = settings.spokenLanguages
        let languages = SpokenLanguages.geminiLocales(spoken.codes)
        let accepted = context.wasAskedForAgain ? SpokenLanguages.automatic : spoken
        let selectedMode: GeminiClient.TranscriptionMode = settings.smartTranscriptionEnabled ? .smart : .verbatim
        let partDuration = durationSeconds / Double(parts.count)
        let deadline = TimeoutPolicy.overallDeadline(audioDuration: partDuration)
        var transcripts: [String] = []
        var modes = Set<GeminiClient.TranscriptionMode>()
        var partial = false
        for part in parts {
            try Task.checkCancellation()
            // A verbatim second chance is local to this part. Never silently
            // downgrade the rest of a Smart dictation.
            var mode = selectedMode
            do {
                let heard = try await transcribePart(
                    part, durationSeconds: partDuration, accepted: accepted,
                    config: config, mode: &mode, languages: languages, vocabulary: vocabulary,
                    deadline: deadline, isAuthorized: isAuthorized
                )
                transcripts.append(heard.text)
                modes.insert(mode)
                partial = partial || heard.isPartial
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                guard !transcripts.isEmpty else { throw error }
                // Preserve validated words and the original audio, as on a
                // failed continuation within a single part.
                partial = true
                break
            }
        }
        try Task.checkCancellation()
        let heard = EngineTranscript(text: LiveProtocol.joinFinals(transcripts), isPartial: partial)
        let mode = modes.count > 1 ? "mixed" : (modes.first ?? selectedMode).rawValue
        return heard.result(modelID: "\(config.transcribeModel)/\(mode)")
    }

    /// The audio guide still specifies 20 MB including base64 (2026-12-25).
    /// Half a capped mono recording fits even uncompressed. Keep the CAF
    /// intact for Retry and never create a remotely stored Files API object.
    static func inlineParts(_ url: URL, ceiling: Int = AudioLimits.requestCeilingBytes(.gemini) ?? 20_000_000) throws -> [Data] {
        let whole = try AudioUpload.flac(from: url)
        if AudioLimits.base64Size(whole.count) <= ceiling - 64 * 1024 { return [whole] }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let length = file.length
        let middle = try quietBoundary(in: file)
        return try [0..<middle, middle..<length].map { try AudioUpload.flac(from: url, frames: $0) }
    }

    /// Cut at the quietest 100 ms near the middle so a pause is preferred
    /// over splitting a word. Capture is always mono Int16.
    private static func quietBoundary(in file: AVAudioFile) throws -> Int64 {
        let middle = file.length / 2
        let rate = Int64(file.processingFormat.sampleRate)
        let radius = min(rate * 5, file.length / 4)
        let window = rate / 10
        guard window > 0, radius >= window,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(window)),
              let samples = buffer.int16ChannelData?[0] else { return middle }
        file.framePosition = middle - radius
        var best = middle
        var minimum = Int64.max
        while file.framePosition + window <= middle + radius {
            let start = file.framePosition
            try file.read(into: buffer, frameCount: AVAudioFrameCount(window))
            guard Int64(buffer.frameLength) == window else { break }
            var energy: Int64 = 0
            for index in 0..<Int(window) {
                let sample = Int64(samples[index])
                energy += sample * sample
            }
            if energy < minimum {
                minimum = energy
                best = start + window / 2
            }
        }
        return best
    }

    private func transcribePart(
        _ flacData: Data, durationSeconds: Double, accepted: SpokenLanguages, config: GeminiConfig,
        mode: inout GeminiClient.TranscriptionMode, languages: [String],
        vocabulary: VocabularyPlan, deadline: TimeInterval, isAuthorized: @escaping @Sendable () -> Bool
    ) async throws -> EngineTranscript {
        var selected = mode
        defer { mode = selected }
        return try await Self.transcriptWithSecondChance(
            durationSeconds: durationSeconds,
            primary: {
                try await EngineHTTP.withTransientRetry(label: "transcribe") {
                    try await sendTranscribe(
                        flacData: flacData, config: config, mode: selected, languages: languages,
                        vocabulary: vocabulary, deadline: deadline, isAuthorized: isAuthorized
                    )
                }
            },
            // Asked again word for word when the languages are known: only that
            // mode can be told them, and smart mode has already had its turn.
            resend: {
                if !languages.isEmpty { selected = .verbatim }
                return try await sendTranscribe(
                    flacData: flacData, config: config, mode: selected, languages: languages,
                    vocabulary: vocabulary, deadline: deadline, isAuthorized: isAuthorized
                )
            },
            isPlausible: { accepted.couldHaveWritten($0) }
        )
    }

    // MARK: - Stages

    /// F9a applies the same boundary to a second request and History retention.
    static let secondChanceMinimum: TimeInterval = 0.5

    /// The primary request plus the F9a second chance, apart from the transport
    /// so its error contract is testable. Returns the trimmed transcript.
    ///
    /// ONLY a successful empty answer is `.emptyTranscript`. A re-send that throws
    /// (.offline, .timeout, .auth, a 429) is reported as exactly that: folding it
    /// into "empty" sent an offline dictation down the silence path — failed and
    /// not retryable, or discarded outright — instead of the retry queue.
    ///
    /// `resend` is nil for a model that would only repeat itself.
    ///
    /// Words the user cannot have said (`isPlausible`) are asked about again
    /// like no words at all, and never inserted: the recording is what is kept.
    static func transcriptWithSecondChance(
        durationSeconds: Double,
        primary: () async throws -> EngineTranscript,
        resend: (() async throws -> EngineTranscript)?,
        isPlausible: (String) -> Bool = { _ in true }
    ) async throws -> EngineTranscript {
        var heard = try await primary()
        var trimmed = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rejectedWords = !trimmed.isEmpty && !isPlausible(trimmed)
        if trimmed.isEmpty || rejectedWords, durationSeconds >= secondChanceMinimum, let resend {
            // An empty result on real audio is sometimes model nondeterminism —
            // one re-send before surfacing anything (audit L25).
            Log.transcription.info("\(trimmed.isEmpty ? "empty transcript" : "a transcript in no language the user speaks", privacy: .public) on \(String(format: "%.1f", durationSeconds))s audio — one re-send")
            heard = try await resend()
            trimmed = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty, isPlausible(trimmed) else {
            if rejectedWords || !trimmed.isEmpty { throw TranscriptionError.untranscribedSpeech }
            throw TranscriptionError.emptyTranscript
        }
        return EngineTranscript(text: trimmed, isPartial: heard.isPartial)
    }

    /// Vocabulary is suppressed once it has PROVABLY broken a request.
    ///
    /// Keyed on the Dictionary's own vocabulary itself rather than a bare flag:
    /// editing the Dictionary changes the key and we try again, so one bad
    /// entry cannot disable the feature until relaunch with nothing telling
    /// the user why. Empty vocabulary is never suppressed.
    private static let vocabularySuppressed = Suppression()
    final class Suppression: Sendable {
        private let blocked = Mutex<[String]?>(nil)
        func isBlocked(_ vocabulary: [String]) -> Bool {
            guard !vocabulary.isEmpty else { return false }
            return blocked.withLock { $0 == vocabulary }
        }
        func block(_ vocabulary: [String]) {
            guard !vocabulary.isEmpty else { return }
            blocked.withLock { $0 = vocabulary }
        }
    }

    /// What one dictation sends as `custom_vocabulary`, keeping the user's
    /// Dictionary distinct from per-window screen hints so a bad screen token
    /// can never blame or suppress the Dictionary.
    struct VocabularyPlan: Equatable {
        /// Sanitized terms from the Dictionary alone (empty when the Dictionary
        /// is empty or its current snapshot is suppressed).
        let dictionary: [String]
        /// Dictionary terms plus sanitized screen hints within the byte cap.
        let combined: [String]
    }

    /// Keyed on the Dictionary alone: screen hints change every dictation, so
    /// a key that included them would never match again.
    static func vocabularyPlan(
        dictionary: DictionaryStore = DictionaryStore(),
        screenTerms: [String],
        suppression: Suppression = vocabularySuppressed
    ) -> VocabularyPlan {
        let own = dictionary.geminiVocabulary()
        guard !suppression.isBlocked(own) else {
            return VocabularyPlan(dictionary: [], combined: [])
        }
        return VocabularyPlan(
            dictionary: own,
            combined: dictionary.geminiVocabulary(adding: screenTerms)
        )
    }

    /// Sends with `plan.combined`, failing open on `.badRequest`:
    /// 1. If screen hints rode along with Dictionary terms, try the Dictionary
    ///    alone first so a strange window token never drops or suppresses it.
    /// 2. If the Dictionary itself fails (or there were only screen hints),
    ///    retry without vocabulary.
    /// 3. Suppress the Dictionary snapshot ONLY when it was in the failing
    ///    request AND the vocabulary-free retry succeeded (so a bad API key's
    ///    400, or a bad screen hint with an empty Dictionary, never latches).
    static func sendWithVocabularyFallback<Heard>(
        plan: VocabularyPlan,
        suppression: Suppression = vocabularySuppressed,
        send: ([String]) async throws -> Heard
    ) async throws -> Heard {
        do {
            return try await send(plan.combined)
        } catch TranscriptionError.badRequest(let message) where !plan.combined.isEmpty && !AudioLimits.isLimitMessage(message) {
            if plan.combined != plan.dictionary, !plan.dictionary.isEmpty {
                Log.transcription.error("transcribe rejected with screen vocabulary (\(message, privacy: .private)) — retrying with dictionary only")
                do {
                    return try await send(plan.dictionary)
                } catch TranscriptionError.badRequest(let dictMessage) where !AudioLimits.isLimitMessage(dictMessage) {
                    Log.transcription.error("transcribe rejected with dictionary vocabulary (\(dictMessage, privacy: .private)) — retrying without it")
                }
            } else {
                Log.transcription.error("transcribe rejected with vocabulary (\(message, privacy: .private)) — retrying without it")
            }
            let text = try await send([])
            if !plan.dictionary.isEmpty {
                suppression.block(plan.dictionary)
            }
            return text
        }
    }

    /// The ONE place a transcription request is sent. Every caller — primary,
    /// silent retry, and the empty-transcript second chance — goes through here.
    private func sendTranscribe(
        flacData: Data, config: GeminiConfig, mode: GeminiClient.TranscriptionMode, languages: [String],
        vocabulary: VocabularyPlan, deadline: TimeInterval, isAuthorized: @escaping @Sendable () -> Bool
    ) async throws -> EngineTranscript {
        try await Self.sendWithVocabularyFallback(plan: vocabulary) { terms in
            try await SpokenLanguages.sending(mode == .verbatim ? languages : [], none: []) { codes in
                try await client.transcribeInteraction(
                    audio: flacData, model: config.transcribeModel, endpoint: config.endpoint,
                    mode: mode, customVocabulary: terms, languageCodes: codes, deadline: deadline,
                    isAuthorized: isAuthorized
                )
            }
        }
    }
}
