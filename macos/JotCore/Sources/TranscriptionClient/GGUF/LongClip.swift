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

/// How a clip reaches a GGUF model that cannot take all of it at once, and
/// what happens to the words after a decode that gave up halfway.
///
/// Two things cost words here. A clip past the model's window is either
/// refused or transcribed badly, so it is cut into pieces, and a cut in the
/// wrong place lands inside a word. And a decode can stop before the audio
/// ends: the library then says that whatever came after was never decoded,
/// and that "splitting it at a different point may not loop"
/// (`TRANSCRIBE_ERR_OUTPUT_REPETITION`, transcribe.h at 0.4.2, read
/// 2026-11-25). So the piece is split and both halves are run again; only
/// what still stops early is reported as partial.
///
/// Where to cut (the middle of the quietest 100 ms in the last five seconds)
/// and Cohere's 35 s are Hex's choices (`anomalyco/hex`, `gguf_session.rs`
/// and `models.rs`, MIT, read 2026-11-25), which it credits to Cohere's
/// reference processor. Pinned by `shared/vectors/long-clip.json`.
enum LongClip {
    static let sampleRate = 16_000

    /// What one run of the model gave back.
    struct Run: Equatable, Sendable {
        var text: String
        /// The decode ended before the audio did.
        var stoppedEarly: Bool
    }

    /// A shorter last piece is padded with silence to this length: some
    /// families refuse, or decode nothing from, a fragment.
    static let minimumPiece = sampleRate * 3 / 2

    /// A piece that stopped early is split only while both halves stay at
    /// least about this long, and at most `splits` times over. Each split is
    /// another run over the same audio, and the caller has a deadline.
    static let minimumHalf = sampleRate * 10
    static let splits = 2

    private static let quietSpan = sampleRate / 10
    private static let searchSpan = sampleRate * 5

    /// The most audio to hand a model in one run, or nil for all of it.
    /// `reportedMilliseconds` is the model's own ceiling, 0 when it has none.
    static func windowSamples(architecture: String, reportedMilliseconds: Int) -> Int? {
        let trained: Int
        switch architecture {
        // The encoder takes 400 s, but the reference processor feeds it 35 s,
        // and past that it drops passages.
        case "cohere_asr": trained = 35_000
        // The window it was trained on; longer is accepted and gets worse.
        case "sensevoice": trained = 30_000
        default: trained = 0
        }
        let limits = [trained, reportedMilliseconds].filter { $0 > 0 }
        return limits.min().map { $0 * (sampleRate / 1_000) }
    }

    /// Consecutive ranges of at most `window` samples covering every sample
    /// once, each cut at the quietest point near the window's end.
    static func pieces(of samples: [Float], window: Int) -> [Range<Int>] {
        precondition(window > 0)
        var ranges: [Range<Int>] = []
        var start = 0
        while samples.count - start > window {
            let search = max(1, min(searchSpan, window / 2))
            let end = start + window
            let cut = quietestPoint(in: samples, from: end - search, to: end)
            ranges.append(start..<cut)
            start = cut
        }
        if start < samples.count { ranges.append(start..<samples.count) }
        return ranges
    }

    /// Transcribes the whole clip through `run`, one piece at a time.
    ///
    /// `canAfford` is asked before a piece is split, with how many samples are
    /// still to be run if it is: a recovery that outlives the caller's deadline
    /// loses the words the first decode already had.
    static func transcribe(
        _ samples: [Float], window: Int?, canAfford: (Int) -> Bool = { _ in true }, run: ([Float]) throws -> Run
    ) throws -> Run {
        guard let window, samples.count > window else {
            return try decode(samples, pending: 0, splitsLeft: splits, canAfford: canAfford, run: run)
        }
        return try join(
            pieces(of: samples, window: window), of: samples, pending: 0, splitsLeft: splits, canAfford: canAfford, run: run
        )
    }

    /// The pieces' words in order. A piece that failed costs its own words and
    /// nobody else's, and makes the result partial; only when nothing at all
    /// was heard is the failure the answer. Digital silence is not run: a model
    /// handed a locked dictation left open before the words invents text for it.
    private static func join(
        _ ranges: [Range<Int>], of samples: [Float], pending: Int, splitsLeft: Int,
        canAfford: (Int) -> Bool, run: ([Float]) throws -> Run
    ) throws -> Run {
        var texts: [String] = []
        var stoppedEarly = false
        var failure: Error?
        var rest = ranges.reduce(0) { $0 + $1.count }
        for range in ranges {
            rest -= range.count
            let piece = Array(samples[range])
            guard holdsSignal(piece) else { continue }
            do {
                let result = try decode(
                    piece, pending: pending + rest, splitsLeft: splitsLeft, canAfford: canAfford, run: run
                )
                if !result.text.isEmpty { texts.append(result.text) }
                // Nothing for a piece someone clearly spoke in is a hole in the
                // text, whatever the model called it.
                let missed = result.text.isEmpty && holdsVoice(piece)
                stoppedEarly = stoppedEarly || result.stoppedEarly || missed
            } catch let error where !(error is CancellationError) {
                Log.transcription.error("a piece of a clip failed: \(String(describing: error), privacy: .public)")
                failure = failure ?? error
                stoppedEarly = true
            }
        }
        if texts.isEmpty, let failure { throw failure }
        return Run(text: texts.joined(separator: " "), stoppedEarly: stoppedEarly)
    }

    /// Whether 100 ms of this is as loud as a voice near the mic (−40 dBFS).
    static func holdsVoice(_ samples: [Float]) -> Bool {
        stride(from: 0, to: samples.count, by: quietSpan).contains { start in
            let span = samples[start..<min(start + quietSpan, samples.count)]
            return span.reduce(0) { $0 + $1 * $1 } / Float(span.count) > 1e-4
        }
    }

    /// Whether there is anything here at all. Digital silence only: a room's
    /// own floor sits far above this, so no voice is ever skipped by it.
    static func holdsSignal(_ samples: [Float]) -> Bool {
        samples.contains { abs($0) > 1e-4 }
    }

    private static func decode(
        _ clip: [Float], pending: Int, splitsLeft: Int, canAfford: (Int) -> Bool, run: ([Float]) throws -> Run
    ) throws -> Run {
        let whole = try run(padded(clip))
        guard whole.stoppedEarly, splitsLeft > 0, clip.count >= 2 * minimumHalf,
              canAfford(clip.count + pending)
        else { return whole }
        let middle = clip.count / 2
        let cut = quietestPoint(in: clip, from: middle - searchSpan / 2, to: middle + searchSpan / 2)
        do {
            let recovered = try join(
                [0..<cut, cut..<clip.count], of: clip, pending: pending, splitsLeft: splitsLeft - 1,
                canAfford: canAfford, run: run
            )
            // Splitting must never cost words: halves that heard less than the
            // first decode did are dropped for it, even when they say they
            // finished. A model can end a piece politely having heard nothing.
            return recovered.text.utf16.count >= whole.text.utf16.count ? recovered : whole
        } catch let error where !(error is CancellationError) {
            return whole
        }
    }

    private static func padded(_ clip: [Float]) -> [Float] {
        clip.isEmpty || clip.count >= minimumPiece
            ? clip : clip + [Float](repeating: 0, count: minimumPiece - clip.count)
    }

    /// The middle of the quietest 100 ms in `from..<to`, the latest on a tie.
    private static func quietestPoint(in samples: [Float], from: Int, to: Int) -> Int {
        let span = min(quietSpan, to - from)
        var energy = 0.0
        for index in from..<(from + span) { energy += square(samples[index]) }
        var quietest = energy
        var start = from
        var next = from + 1
        while next + span <= to {
            energy += square(samples[next + span - 1]) - square(samples[next - 1])
            if energy <= quietest {
                quietest = energy
                start = next
            }
            next += 1
        }
        return max(start + span / 2, from + 1)
    }

    private static func square(_ sample: Float) -> Double {
        Double(sample) * Double(sample)
    }
}
