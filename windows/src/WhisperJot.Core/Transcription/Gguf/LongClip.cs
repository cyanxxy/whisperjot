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

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>What one run of a model gave back.</summary>
/// <param name="Text">The words, possibly none.</param>
/// <param name="StoppedEarly">The decode ended before the audio did.</param>
public readonly record struct ClipRun(string Text, bool StoppedEarly);

/// <summary>
/// How a clip reaches a GGUF model that cannot take all of it at once, and what
/// happens to the words after a decode that gave up halfway.
/// </summary>
/// <remarks>
/// The port of the macOS app's <c>LongClip</c>, where the reasons for each
/// number are, pinned by <c>shared/vectors/long-clip.json</c>. A clip past the
/// model's window is refused or transcribed badly, so it is cut into pieces at
/// quiet points. After a decode that stopped early the library says the rest
/// was never decoded and that splitting elsewhere may not loop
/// (<c>TRANSCRIBE_ERR_OUTPUT_REPETITION</c>, transcribe.h, read 2026-11-25), so
/// the piece is split and both halves run again; only what still stops early is
/// reported as partial.
/// </remarks>
public static class LongClip
{
    private const int SampleRate = 16_000;

    /// <summary>A shorter last piece is padded with silence to this length.</summary>
    internal const int MinimumPiece = SampleRate * 3 / 2;

    /// <summary>A piece is split only while both halves stay at least about this long.</summary>
    internal const int MinimumHalf = SampleRate * 10;

    /// <summary>How many times over a piece is split: each split runs the same audio once more.</summary>
    internal const int Splits = 2;

    private const int QuietSpan = SampleRate / 10;
    private const int SearchSpan = SampleRate * 5;

    /// <summary>The most audio to hand a model in one run, or null for all of it.</summary>
    /// <param name="architecture">The model's architecture, as its file names it.</param>
    /// <param name="reportedMilliseconds">The model's own ceiling, 0 when it has none.</param>
    public static int? WindowSamples(string architecture, long reportedMilliseconds)
    {
        long trained = architecture switch
        {
            // The encoder takes 400 s, but the reference processor feeds it
            // 35 s, and past that it drops passages.
            "cohere_asr" => 35_000,
            // The window it was trained on; longer is accepted and gets worse.
            "sensevoice" => 30_000,
            _ => 0,
        };
        var limit = (trained, reportedMilliseconds) switch
        {
            ( > 0, > 0) => Math.Min(trained, reportedMilliseconds),
            ( > 0, _) => trained,
            (_, > 0) => reportedMilliseconds,
            _ => 0,
        };
        // Past what an array can hold, a limit is no limit.
        return limit > 0 && limit <= int.MaxValue / (SampleRate / 1_000) ? (int)(limit * (SampleRate / 1_000)) : null;
    }

    /// <summary>
    /// Consecutive pieces of at most <paramref name="window"/> samples covering
    /// every sample once, each cut at the quietest point near the window's end.
    /// </summary>
    public static IReadOnlyList<Range> Pieces(ReadOnlySpan<float> samples, int window)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(window);
        var pieces = new List<Range>();
        var start = 0;
        while (samples.Length - start > window)
        {
            var search = Math.Max(1, Math.Min(SearchSpan, window / 2));
            var end = start + window;
            var cut = QuietestPoint(samples, end - search, end);
            pieces.Add(start..cut);
            start = cut;
        }
        if (start < samples.Length)
        {
            pieces.Add(start..samples.Length);
        }
        return pieces;
    }

    /// <summary>Transcribes the whole clip through <paramref name="run"/>, one piece at a time.</summary>
    /// <param name="samples">16 kHz mono, in [-1, 1].</param>
    /// <param name="window">From <see cref="WindowSamples"/>.</param>
    /// <param name="run">One run of the model.</param>
    /// <param name="canAfford">
    /// Asked before a piece is split, with how many samples are still to be run
    /// if it is: a recovery that outlives the caller's deadline loses the words
    /// the first decode already had. Null always affords it.
    /// </param>
    public static ClipRun Transcribe(float[] samples, int? window, Func<float[], ClipRun> run, Func<int, bool>? canAfford = null)
    {
        ArgumentNullException.ThrowIfNull(samples);
        ArgumentNullException.ThrowIfNull(run);
        var decoder = new Decoder(run, canAfford ?? (_ => true));
        return window is { } limit && samples.Length > limit
            ? decoder.Join(Pieces(samples, limit), samples, pending: 0, Splits)
            : decoder.Decode(samples, pending: 0, Splits);
    }

    /// <summary>
    /// Whether there is anything here at all. Digital silence only: a room's own
    /// floor sits far above this, so no voice is ever skipped by it.
    /// </summary>
    private static bool HoldsSignal(float[] samples) => Array.Exists(samples, sample => MathF.Abs(sample) > 1e-4f);

    /// <summary>Whether 100 ms of this is as loud as a voice near the mic (−40 dBFS).</summary>
    internal static bool HoldsVoice(ReadOnlySpan<float> samples)
    {
        while (!samples.IsEmpty)
        {
            var span = samples[..Math.Min(QuietSpan, samples.Length)];
            var energy = 0f;
            foreach (var sample in span)
            {
                energy += sample * sample;
            }
            if (energy / span.Length > 1e-4f)
            {
                return true;
            }
            samples = samples[span.Length..];
        }
        return false;
    }

    private sealed class Decoder(Func<float[], ClipRun> run, Func<int, bool> canAfford)
    {
        /// <summary>
        /// The pieces' words in order. A piece that failed costs its own words
        /// and nobody else's, and makes the result partial; only when nothing at
        /// all was heard is the failure the answer. Digital silence is not run: a
        /// model handed a locked dictation left open before the words invents
        /// text for it.
        /// </summary>
        [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
            Justification = "Never lose words: whatever a piece failed with, the other pieces' words are kept, and it is rethrown when there are none.")]
        public ClipRun Join(IReadOnlyList<Range> pieces, float[] samples, int pending, int splitsLeft)
        {
            var texts = new List<string>();
            var stoppedEarly = false;
            System.Runtime.ExceptionServices.ExceptionDispatchInfo? failure = null;
            var rest = pieces.Sum(piece => piece.GetOffsetAndLength(samples.Length).Length);
            foreach (var range in pieces)
            {
                var piece = samples[range];
                rest -= piece.Length;
                if (!HoldsSignal(piece))
                {
                    continue;
                }
                try
                {
                    var result = Decode(piece, pending + rest, splitsLeft);
                    if (result.Text.Length > 0)
                    {
                        texts.Add(result.Text);
                    }
                    // Nothing for a piece someone clearly spoke in is a hole in
                    // the text, whatever the model called it.
                    stoppedEarly |= result.StoppedEarly || (result.Text.Length == 0 && HoldsVoice(piece));
                }
                catch (Exception e) when (e is not OperationCanceledException)
                {
                    failure ??= System.Runtime.ExceptionServices.ExceptionDispatchInfo.Capture(e);
                    stoppedEarly = true;
                }
            }
            if (texts.Count == 0)
            {
                failure?.Throw();
            }
            return new ClipRun(string.Join(' ', texts), stoppedEarly);
        }

        [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
            Justification = "Never lose words: whatever a recovery failed with, the first decode's words are kept.")]
        public ClipRun Decode(float[] clip, int pending, int splitsLeft)
        {
            var whole = run(Padded(clip));
            if (!whole.StoppedEarly || splitsLeft == 0 || clip.Length < 2 * MinimumHalf || !canAfford(clip.Length + pending))
            {
                return whole;
            }
            var middle = clip.Length / 2;
            var cut = QuietestPoint(clip, middle - (SearchSpan / 2), middle + (SearchSpan / 2));
            try
            {
                var recovered = Join(new Range[] { ..cut, cut.. }, clip, pending, splitsLeft - 1);
                // Splitting must never cost words: halves that heard less than
                // the first decode did are dropped for it, even when they say
                // they finished. A model can end a piece politely having heard
                // nothing.
                return recovered.Text.Length >= whole.Text.Length ? recovered : whole;
            }
            catch (Exception e) when (e is not OperationCanceledException)
            {
                return whole;
            }
        }
    }

    private static float[] Padded(float[] clip)
    {
        if (clip.Length is 0 or >= MinimumPiece)
        {
            return clip;
        }
        var padded = new float[MinimumPiece];
        clip.CopyTo(padded, 0);
        return padded;
    }

    /// <summary>The middle of the quietest 100 ms between two points, the latest on a tie.</summary>
    private static int QuietestPoint(ReadOnlySpan<float> samples, int from, int to)
    {
        var span = Math.Min(QuietSpan, to - from);
        var energy = 0.0;
        for (var i = from; i < from + span; i++)
        {
            energy += Square(samples[i]);
        }
        var quietest = energy;
        var start = from;
        for (var next = from + 1; next + span <= to; next++)
        {
            energy += Square(samples[next + span - 1]) - Square(samples[next - 1]);
            if (energy <= quietest)
            {
                quietest = energy;
                start = next;
            }
        }
        return Math.Max(start + (span / 2), from + 1);
    }

    private static double Square(float sample) => (double)sample * sample;
}
