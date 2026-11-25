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
#if JOT_GGUF
import CTranscribe
#endif

/// A GGUF model from `GGUFCatalog`, transcribing on Metal through
/// transcribe.cpp.
///
/// It sits behind the same `TranscriptionEngine` protocol as Parakeet and
/// Apple Speech, which is the point: the speech gate, the Dictionary, the
/// artifact strip, History and the retry queue all apply to it without
/// knowing it exists.
///
/// The one thing it does that the others cannot: the library takes the
/// Dictionary **as a run parameter** (`transcribe_run_params.vocabulary`,
/// custom terms in priority order), so `keywords` reaches the decoder itself
/// rather than being applied to its output. Of the catalog's families
/// `docs/prompting.md` lists Whisper and Qwen3-ASR as supporting it (read
/// 2026-11-08); the rest ignore it with a warning, which costs nothing — so
/// the terms are always passed and the library decides.
public struct GGUFEngine: TranscriptionEngine {
    private let artifact: @Sendable () -> GGUFCatalog.Artifact?

    public init(artifact: @escaping @Sendable () -> GGUFCatalog.Artifact? = { SettingsStore().ggufModel }) {
        self.artifact = artifact
    }

    public var modelID: String { artifact()?.id ?? "gguf" }
    public var answersTheSameTwice: Bool { true }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        guard TranscribeNative.isAvailable else {
            throw TranscriptionError.modelUnavailable(
                model: modelID, detail: "This build has no GGUF runtime"
            )
        }
        guard let artifact = artifact() else {
            throw TranscriptionError.modelUnavailable(
                model: modelID, detail: "Choose a model in Settings → Transcription"
            )
        }
        guard GGUFCatalog.isInstalled(artifact) else {
            // Kept, not failed — the recording waits in History for the
            // download, the same promise the other local engines make.
            throw TranscriptionError.modelUnavailable(
                model: artifact.id,
                detail: "Download \(artifact.displayName) (\(artifact.downloadSize)) in Settings → Transcription"
            )
        }
        let samples = try Self.samples(of: cafURL)
        guard !samples.isEmpty else { throw TranscriptionError.emptyTranscript }
        do {
            let raw = try await GeminiClient.withDeadline(seconds: deadline) {
                try await GGUFRuntime.shared.transcribe(
                    samples: samples, artifact: artifact, vocabulary: keywords
                )
            }
            let text = LocalTranscriptHygiene.strip(raw)
            if text.isEmpty, !raw.isEmpty {
                Log.transcription.info("\(artifact.id, privacy: .public) produced only a model artifact — reading it as silence")
                throw TranscriptionError.emptyTranscript
            }
            guard !text.isEmpty else { throw TranscriptionError.emptyTranscript }
            return text
        } catch let error as TranscriptionError {
            throw error
        } catch is GeminiClient.DeadlineExceeded {
            throw TranscriptionError.localModel("gguf: no answer within the deadline")
        } catch {
            throw TranscriptionError.localModel("gguf: \(error.localizedDescription)")
        }
    }

    /// The capture CAF as the 16 kHz mono float samples the library takes.
    ///
    /// Our captures are already 16 kHz mono Int16, so this is a format
    /// conversion rather than a resample; `AVAudioFile`'s Float32 processing
    /// format does it on the way out.
    static func samples(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        var samples: [Float] = []
        samples.reserveCapacity(Int(file.length))
        let chunk: AVAudioFrameCount = 16_000
        while file.framePosition < file.length {
            let remaining = AVAudioFrameCount(file.length - file.framePosition)
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: min(chunk, remaining)
            ) else { break }
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData else { break }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
        }
        return samples
    }
}

/// The loaded GGUF model, one at a time.
///
/// An actor because the library's own contract is that one run, batch or
/// stream may be active per session at a time — serialising here is what
/// makes that true without every caller knowing it. Switching model frees the
/// old session first: these are hundreds of megabytes and two must never be
/// resident because a setting changed mid-dictation.
actor GGUFRuntime {
    static let shared = GGUFRuntime()

    private init() {}

    #if JOT_GGUF
    private var session: OpaquePointer?
    private var loadedID: String?
    /// The longest clip this model takes in one run, in samples, when it has a
    /// ceiling at all. Read from the model's own capabilities at load.
    private var maxSamplesPerRun: Int?
    /// Whether the load fell back to the CPU, so a reload does not try the GPU
    /// again for this model in this process.
    private var onCPU = false
    /// When this model last ran, for the idle sweeper.
    private var lastRunAt: ContinuousClock.Instant?

    // No deinit. This is a process-lifetime singleton, so one would never
    // run — and leaving the session alive at exit is the safer end anyway:
    // ggml's Metal teardown aborts if its device list is destroyed while
    // buffers are still live, which is why Hex ends its process with `_exit`
    // rather than letting static destructors run. `unload()` is the real
    // release, called when the model changes.

    func transcribe(
        samples: [Float], artifact: GGUFCatalog.Artifact, vocabulary: [String]
    ) async throws -> String {
        _ = try loaded(artifact)
        // Stamped on the way out as well as in: a long clip must not look
        // idle the moment it finishes.
        lastRunAt = ContinuousClock.now
        defer { lastRunAt = ContinuousClock.now }
        // The Dictionary, handed to the model rather than applied to its
        // output. The library routes it per family — a bias on the decoder
        // where that exists, a context prompt where it does not — so this one
        // call covers Whisper, Qwen3-ASR, Parakeet and the rest.
        let terms = ParakeetVocabulary.usableTerms(from: vocabulary)

        // Whisper chunks long audio inside the library and reports no ceiling.
        // The families that do report one (`max_audio_ms > 0`) either enforce
        // it — a longer clip is refused outright with INPUT_TOO_LONG, which
        // would cost the user a long dictation entirely — or were trained on
        // that window and get less accurate past it. Either way the clip is
        // split here, as Hex does (`transcribe_chunked`,
        // `max_audio_chunk_samples`), rather than handed over whole.
        guard let limit = maxSamplesPerRun, samples.count > limit else {
            return try run(samples, terms: terms, artifact: artifact)
        }
        Log.transcription.info(
            "\(artifact.id, privacy: .public): \(samples.count / 16, privacy: .public) ms of audio over a \(limit / 16, privacy: .public) ms window — running it in pieces"
        )
        var pieces: [String] = []
        var start = 0
        while start < samples.count {
            try Task.checkCancellation()
            let end = min(start + limit, samples.count)
            let chunk = Array(samples[start..<end])
            start = end
            // A chunk of a long clip can be nothing at all — a locked
            // dictation left open before the words — and a model handed
            // silence invents text for it. Only true silence is skipped, far
            // below any room: a quiet voice must still reach the model.
            guard Self.holdsSignal(chunk) else {
                Log.transcription.info("skipped a silent piece of a long clip")
                continue
            }
            let text = try run(chunk, terms: terms, artifact: artifact)
            if !text.isEmpty { pieces.append(text) }
        }
        return pieces.joined(separator: " ")
    }

    /// One `transcribe_run`, retried on the CPU if the device failed.
    private func run(
        _ samples: [Float], terms: [String], artifact: GGUFCatalog.Artifact
    ) throws -> String {
        do {
            return try runOnce(samples, terms: terms)
        } catch Failure.backend(let why) {
            // The library documents this one as recoverable in-process: free
            // the session and model, reload on the CPU, retry. Slow beats
            // losing the words.
            Log.transcription.error(
                "\(artifact.id, privacy: .public) failed on the GPU (\(why, privacy: .public)) — reloading on the CPU"
            )
            unload()
            onCPU = true
            _ = try loaded(artifact)
            return try runOnce(samples, terms: terms)
        }
    }

    private func runOnce(_ samples: [Float], terms: [String]) throws -> String {
        guard let session else { throw Failure.unavailable }
        guard !samples.isEmpty else { return "" }
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        let status = terms.withCStrings { pointers in
            if !pointers.isEmpty {
                params.vocabulary = pointers.baseAddress
                params.n_vocabulary = Int32(pointers.count)
            }
            return samples.withUnsafeBufferPointer { audio in
                transcribe_run(session, audio.baseAddress, Int32(audio.count), &params)
            }
        }
        switch status {
        case TRANSCRIBE_OK:
            return Self.text(of: session)
        case TRANSCRIBE_ERR_OUTPUT_TRUNCATED, TRANSCRIBE_ERR_OUTPUT_REPETITION,
             TRANSCRIBE_ERR_ABORTED:
            // Result-bearing failures: the decode stopped early — the budget
            // ran out, the output started looping — but what it did hear is
            // readable through the accessors. Throwing here would discard
            // words the model transcribed.
            let text = Self.text(of: session)
            guard !text.isEmpty else { throw Failure.run(TranscribeNative.statusText(status)) }
            Log.transcription.error(
                "\(TranscribeNative.statusText(status), privacy: .public) — keeping the partial transcript"
            )
            return text
        case TRANSCRIBE_ERR_INPUT_TOO_SHORT:
            // Nothing was computed and nothing was said: too little audio to
            // decode reads as silence, not as a failure to report.
            return ""
        case TRANSCRIBE_ERR_BACKEND:
            throw Failure.backend(TranscribeNative.statusText(status))
        default:
            // Every other status leaves the PREVIOUS run's result in place, so
            // the accessors are not read here: doing so would hand back the
            // last dictation's words as if they were these.
            throw Failure.run(TranscribeNative.statusText(status))
        }
    }

    private static func text(of session: OpaquePointer) -> String {
        guard let text = transcribe_full_text(session) else { return "" }
        return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Loads the model without running it, so a dictation that follows an
    /// idle unload pays for the load while the user is still speaking.
    /// Returns at once when it is already loaded.
    func prewarm(_ artifact: GGUFCatalog.Artifact) throws {
        _ = try loaded(artifact)
        // Stamped, so a model that was loaded and then never used is still
        // given back by the idle sweeper.
        lastRunAt = ContinuousClock.now
    }

    /// Whether a chunk holds anything at all. Digital silence only: a room's
    /// own floor sits far above this, so no voice is ever skipped by it.
    static func holdsSignal(_ samples: [Float]) -> Bool {
        samples.contains { abs($0) > 1e-4 }
    }

    private func loaded(_ artifact: GGUFCatalog.Artifact) throws -> OpaquePointer {
        if let session, loadedID == artifact.id { return session }
        unload()
        // Backends come up before the first load, never at launch: a Metal
        // device is created here.
        guard onCPU || TranscribeNative.hasMetal else { throw Failure.noMetal }

        var load = transcribe_model_load_params()
        transcribe_model_load_params_init(&load)
        // Metal explicitly, not AUTO. A model that silently landed on the CPU
        // would transcribe at a fraction of the speed and the only symptom
        // would be a slow dictation.
        load.backend = onCPU ? TRANSCRIBE_BACKEND_CPU : TRANSCRIBE_BACKEND_METAL

        var sessionParams = transcribe_session_params()
        transcribe_session_params_init(&sessionParams)
        // On the GPU only a per-token decoder runs on the CPU, and the
        // library's default of up to eight spinning workers stalls it on a
        // busy Mac: Hex measured 13.5 s against 1.8 s for 90 s of audio under
        // load (Parakeet; `session_options`, MIT, read 2026-11-25).
        sessionParams.n_threads = onCPU ? 0 : 1

        let started = ContinuousClock.now
        var created: OpaquePointer?
        let path = GGUFCatalog.fileURL(artifact).path
        let status = transcribe_open(path, &load, &sessionParams, &created)
        guard status == TRANSCRIBE_OK, let created else {
            throw Failure.load(artifact.displayName, TranscribeNative.statusText(status))
        }
        session = created
        loadedID = artifact.id
        maxSamplesPerRun = Self.audioCeiling(of: created)
        Log.transcription.info(
            "loaded \(artifact.id, privacy: .public) on \(self.onCPU ? "the CPU" : "Metal", privacy: .public) in \(Self.milliseconds(since: started), privacy: .public) ms, window \(self.maxSamplesPerRun.map { "\($0 / 16) ms" } ?? "unbounded", privacy: .public)"
        )
        return created
    }

    /// The model's own ceiling on one run, in samples at 16 kHz. nil when it
    /// reports none — Whisper chunks internally and says so this way.
    private static func audioCeiling(of session: OpaquePointer) -> Int? {
        guard let model = transcribe_get_model(session) else { return nil }
        var capabilities = transcribe_capabilities()
        transcribe_capabilities_init(&capabilities)
        guard transcribe_model_get_capabilities(model, &capabilities) == TRANSCRIBE_OK,
              capabilities.max_audio_ms > 0
        else { return nil }
        // 16 samples per millisecond: the library takes 16 kHz mono only.
        return Int(capabilities.max_audio_ms) * 16
    }

    func unload() {
        if let session { transcribe_session_free(session) }
        session = nil
        loadedID = nil
        maxSamplesPerRun = nil
        lastRunAt = nil
    }

    /// Frees the model if nothing has run for `idle`. The actor serializes
    /// this against a run, so it never frees a session mid-transcription.
    func unloadIfIdle(after idle: Duration) {
        guard session != nil, let lastRunAt, ContinuousClock.now - lastRunAt >= idle else { return }
        Log.transcription.info(
            "unloaded \(self.loadedID ?? "GGUF model", privacy: .public) after \(idle.components.seconds, privacy: .public)s idle"
        )
        unload()
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
    #else
    func transcribe(
        samples: [Float], artifact: GGUFCatalog.Artifact, vocabulary: [String]
    ) async throws -> String {
        throw Failure.unavailable
    }

    func unload() {}

    func unloadIfIdle(after idle: Duration) {}

    func prewarm(_ artifact: GGUFCatalog.Artifact) throws {}
    #endif

    enum Failure: Error {
        case unavailable
        case noMetal
        case load(String, String)
        case run(String)
        /// The compute device failed. The library documents this as
        /// recoverable by reloading on the CPU, which is why it is its own
        /// case rather than a `run` message.
        case backend(String)

        var localizedDescription: String {
            switch self {
            case .unavailable: return "this build has no GGUF runtime"
            case .noMetal: return "no Metal device"
            case .load(let model, let why): return "could not load \(model): \(why)"
            case .run(let why): return why
            case .backend(let why): return why
            }
        }
    }
}

extension Array where Element == String {
    /// Runs `body` with a C array of NUL-terminated copies of these strings,
    /// valid only for the call.
    ///
    /// Written out rather than nested `withCString` calls because the library
    /// wants them all alive at once, and a recursive closure chain over an
    /// unbounded list is both unreadable and a stack risk.
    func withCStrings<R>(_ body: (UnsafeBufferPointer<UnsafePointer<CChar>?>) throws -> R) rethrows -> R {
        let copies = map { strdup($0) }
        defer { copies.forEach { free($0) } }
        let pointers = copies.map { UnsafePointer<CChar>($0) }
        return try pointers.withUnsafeBufferPointer { try body($0) }
    }
}
