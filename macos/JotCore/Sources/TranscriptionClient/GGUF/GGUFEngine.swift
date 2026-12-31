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
    /// Terms reach the decoder as text, not as a sound to spot, so Parakeet's
    /// three-letter floor does not apply: it dropped "AI" and most Chinese and
    /// Japanese names.
    static let minimumTermLength = 2

    private let artifact: @Sendable () -> GGUFCatalog.Artifact?
    /// Whose request this is: a saved recording gives way to a dictation.
    var context: DictationContext?

    public init(artifact: @escaping @Sendable () -> GGUFCatalog.Artifact? = { SettingsStore().ggufModel }) {
        self.artifact = artifact
    }

    public func forRequest() -> Self {
        let selected = artifact()
        return Self(artifact: { selected })
    }

    public var modelID: String { artifact()?.id ?? "gguf" }
    public var answersTheSameTwice: Bool { true }

    public func transcribe(cafURL: URL, keywords: [String], deadline: TimeInterval) async throws -> String {
        try await transcript(cafURL: cafURL, keywords: keywords, deadline: deadline).text
    }

    public func transcript(
        cafURL: URL, keywords: [String], deadline: TimeInterval
    ) async throws -> EngineTranscript {
        guard TranscribeNative.isAvailable else {
            throw TranscriptionError.modelUnavailable(
                model: modelID, detail: "This build has no GGUF runtime"
            )
        }
        guard let artifact = artifact() else {
            throw TranscriptionError.modelUnavailable(
                model: "gguf", detail: "Choose a model in Settings → Transcription"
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
        let result = try await GGUFRuntime.turn.transcript(
            of: cafURL, context: context, errorPrefix: "gguf", artifactLabel: artifact.id, deadline: deadline
        ) { until in
            let raw = try await GGUFRuntime.shared.transcribe(
                samples: samples, artifact: artifact, vocabulary: keywords, until: until
            )
            return EngineTranscript(text: raw.text, isPartial: raw.stoppedEarly)
        }
        guard !result.text.isEmpty else { throw TranscriptionError.emptyTranscript }
        return result
    }

    /// The capture CAF as the 16 kHz mono float samples the library takes.
    ///
    /// Our captures are already 16 kHz mono Int16, so this is a format
    /// conversion rather than a resample; `AVAudioFile`'s Float32 processing
    /// format does it on the way out.
    static func samples(of url: URL) throws -> [Float] {
        var samples: [Float] = []
        try CaptureSamples.read(url) { samples.append(contentsOf: $0) }
        return samples
    }
}

/// One second per block so TinyASR can drain as it reads. AVAudioFile's
/// processing format converts Int16 to Float32 without resampling (Apple
/// AVAudioFile.read(into:frameCount:) and floatChannelData, 2026-12-30).
enum CaptureSamples {
    static func read(_ url: URL, receive: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let length = file.length
        guard format.channelCount == 1, format.sampleRate == 16_000, length >= 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000),
              let channel = buffer.floatChannelData else {
            throw TranscriptionError.localModel("Invalid recording format")
        }
        while file.framePosition < length {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(length - file.framePosition, 16_000))
            try file.read(into: buffer, frameCount: count)
            // A short read must never let a truncated prefix look complete.
            guard buffer.frameLength == count else {
                throw TranscriptionError.localModel("Could not read the full recording")
            }
            try receive(UnsafeBufferPointer(start: channel[0], count: Int(count)))
        }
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
    /// Who may decode or prewarm next.
    static let turn = LocalTurn()

    private init() {}

    #if JOT_GGUF
    private var session: OpaquePointer?
    private var loadedID: String?
    /// The longest clip this model is given in one run, in samples, when there
    /// is a limit at all (`LongClip.windowSamples`).
    private var window: Int?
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
        samples: [Float], artifact: GGUFCatalog.Artifact, vocabulary: [String], until deadline: ContinuousClock.Instant
    ) async throws -> LongClip.Run {
        // A load cannot be interrupted, and it frees the model already here.
        try Task.checkCancellation()
        _ = try loaded(artifact)
        // Stamped on the way out as well as in: a long clip must not look
        // idle the moment it finishes.
        lastRunAt = ContinuousClock.now
        defer { lastRunAt = ContinuousClock.now }
        // The Dictionary, handed to the model rather than applied to its
        // output. The library routes it per family — a bias on the decoder
        // where that exists, a context prompt where it does not — so this one
        // call covers Whisper, Qwen3-ASR, Parakeet and the rest.
        let terms = ParakeetVocabulary.usableTerms(from: vocabulary, minimumLength: GGUFEngine.minimumTermLength)

        // Whisper, Parakeet and GigaAM take any length; the families that do
        // not are handed pieces, and a piece whose decode stopped before its
        // audio did is split and run again (`LongClip`).
        return try await Self.runPieces(samples, window: window, until: deadline) { piece, abort in
            try run(piece, terms: terms, artifact: artifact, abort: abort)
        }
    }

    /// One `transcribe_run`, retried on the CPU if the device failed.
    private func run(
        _ samples: [Float], terms: [String], artifact: GGUFCatalog.Artifact, abort: AbortSignal
    ) throws -> LongClip.Run {
        do {
            return try runOnce(samples, terms: terms, abort: abort)
        } catch Failure.backend(let why) {
            // The library documents this one as recoverable in-process: free
            // the session and model, reload on the CPU, retry. Slow beats
            // losing the words. Not for a request nobody is waiting for: the
            // CPU load would hold up whoever is next.
            try Task.checkCancellation()
            Log.transcription.error(
                "\(artifact.id, privacy: .public) failed on the GPU (\(why, privacy: .public)) — reloading on the CPU"
            )
            unload()
            onCPU = true
            _ = try loaded(artifact)
            return try runOnce(samples, terms: terms, abort: abort)
        }
    }

    private func runOnce(_ samples: [Float], terms: [String], abort: AbortSignal) throws -> LongClip.Run {
        guard let session else { throw Failure.unavailable }
        guard !samples.isEmpty else { return LongClip.Run(text: "", stoppedEarly: false) }
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        // Polled on the run thread between decode steps (transcribe.h,
        // "Cancellation", at 0.4.2). The signal outlives the run: it is held
        // for the whole call and the callback is cleared before returning.
        let status = withExtendedLifetime(abort) {
            transcribe_set_abort_callback(session, { signal in
                guard let signal else { return false }
                return Unmanaged<AbortSignal>.fromOpaque(signal).takeUnretainedValue().shouldStop
            }, Unmanaged.passUnretained(abort).toOpaque())
            defer { transcribe_set_abort_callback(session, nil, nil) }
            return terms.withCStrings { pointers in
                if !pointers.isEmpty {
                    params.vocabulary = pointers.baseAddress
                    params.n_vocabulary = Int32(pointers.count)
                }
                return samples.withUnsafeBufferPointer { audio in
                    transcribe_run(session, audio.baseAddress, Int32(audio.count), &params)
                }
            }
        }
        switch status {
        case TRANSCRIBE_OK:
            return LongClip.Run(text: Self.text(of: session), stoppedEarly: false)
        case TRANSCRIBE_ERR_OUTPUT_TRUNCATED, TRANSCRIBE_ERR_OUTPUT_REPETITION,
             TRANSCRIBE_ERR_ABORTED:
            if status == TRANSCRIBE_ERR_ABORTED { try Task.checkCancellation() }
            // Result-bearing failures: the decode stopped early — the budget
            // ran out, the output started looping — but what it did hear is
            // readable through the accessors. Throwing here would discard
            // words the model transcribed; returning it as complete would
            // lose the ones it did not reach.
            let text = Self.text(of: session)
            guard !text.isEmpty else { throw Failure.run(TranscribeNative.statusText(status)) }
            Log.transcription.error(
                "\(TranscribeNative.statusText(status), privacy: .public) after \(samples.count / 16, privacy: .public) ms of audio"
            )
            return LongClip.Run(text: text, stoppedEarly: true)
        case TRANSCRIBE_ERR_INPUT_TOO_SHORT:
            // Nothing was computed and nothing was said: too little audio to
            // decode reads as silence, not as a failure to report.
            return LongClip.Run(text: "", stoppedEarly: false)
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
        window = LongClip.windowSamples(
            architecture: artifact.architecture, reportedMilliseconds: Self.reportedCeiling(of: created)
        )
        Log.transcription.info(
            "loaded \(artifact.id, privacy: .public) on \(self.onCPU ? "the CPU" : "Metal", privacy: .public) in \(started.elapsedMilliseconds, privacy: .public) ms, window \(self.window.map { "\($0 / 16) ms" } ?? "unbounded", privacy: .public)"
        )
        return created
    }

    /// The model's own ceiling on one run, in milliseconds; 0 when it has none.
    private static func reportedCeiling(of session: OpaquePointer) -> Int {
        guard let model = transcribe_get_model(session) else { return 0 }
        var capabilities = transcribe_capabilities()
        transcribe_capabilities_init(&capabilities)
        guard transcribe_model_get_capabilities(model, &capabilities) == TRANSCRIBE_OK else { return 0 }
        return Int(capabilities.max_audio_ms)
    }

    func unload() {
        if let session { transcribe_session_free(session) }
        session = nil
        loadedID = nil
        window = nil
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
    #else
    func transcribe(
        samples: [Float], artifact: GGUFCatalog.Artifact, vocabulary: [String], until deadline: ContinuousClock.Instant
    ) async throws -> LongClip.Run {
        throw Failure.unavailable
    }

    func unload() {}

    func unloadIfIdle(after idle: Duration) {}

    func prewarm(_ artifact: GGUFCatalog.Artifact) throws {}
    #endif

    /// How long before the caller's deadline a run is told to stop. The
    /// library polls between decode steps (10-50 ms on the CPU) but cannot
    /// stop inside the encoder, so this leaves room for one encoder pass.
    static let abortLead: Duration = .seconds(1)

    /// Runs `LongClip.transcribe` under an `AbortSignal` tied to both the
    /// deadline and task cancellation, apart from the native session so the
    /// multi-piece abort and cancel rules are unit-tested without a model.
    static func runPieces(
        isolation: isolated (any Actor)? = #isolation,
        _ samples: [Float],
        window: Int?,
        until deadline: ContinuousClock.Instant,
        abortLead: Duration = abortLead,
        run: (_ piece: [Float], _ abort: AbortSignal) throws -> LongClip.Run
    ) async throws -> LongClip.Run {
        var spent = Duration.zero
        var decoded = 0
        var heardAny = false
        // `transcribe_run` blocks this actor until it returns, and neither the
        // deadline nor a cancel can reach it except through this signal. It
        // trips a little before the caller's deadline so the run hands back
        // the words it has (`TRANSCRIBE_ERR_ABORTED` keeps them) rather than
        // being discarded whole when the deadline fires.
        let abort = AbortSignal(at: deadline - abortLead)
        return try await withTaskCancellationHandler {
            try LongClip.transcribe(samples, window: window, canAfford: { remaining in
                // Once abort has tripped, never split and re-run — even on a
                // short deadline where the pace estimate still looks affordable.
                guard !abort.shouldStop, decoded > 0 else { return false }
                // At this clip's own pace so far, with half as much again to spare.
                return ContinuousClock.now + spent * (1.5 * Double(remaining) / Double(decoded)) < deadline
            }, run: { piece in
                try Task.checkCancellation()
                if abort.shouldStop {
                    // `transcribe_run` does not poll abort before encoding, so
                    // starting another piece after abort already tripped would
                    // run past the deadline and discard earlier pieces' words.
                    if heardAny { return LongClip.Run(text: "", stoppedEarly: true) }
                    throw Failure.run("aborted")
                }
                let started = ContinuousClock.now
                defer {
                    spent += ContinuousClock.now - started
                    decoded += piece.count
                }
                let result = try run(piece, abort)
                if result.stoppedEarly { try Task.checkCancellation() }
                if !result.text.isEmpty { heardAny = true }
                return result
            })
        } onCancel: {
            abort.raise()
        }
    }

    /// Tells a native run to stop: raised by a cancel, or due at a time. Read
    /// from the run thread, so the raised flag is atomic.
    final class AbortSignal: Sendable {
        private let raised = Atomic(false)
        private let due: ContinuousClock.Instant

        init(at due: ContinuousClock.Instant) {
            self.due = due
        }

        func raise() { raised.store(true, ordering: .relaxed) }

        var shouldStop: Bool { raised.load(ordering: .relaxed) || ContinuousClock.now >= due }
    }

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
