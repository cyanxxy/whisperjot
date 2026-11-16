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

namespace WhisperJot.Core.Presentation;

/// <summary>The brand colours, in the order the transcribing sweep travels through them.</summary>
public enum BrandColour
{
    /// <summary>Blue, and the only colour while listening.</summary>
    Blue,
    /// <summary>Red.</summary>
    Red,
    /// <summary>Yellow.</summary>
    Yellow,
    /// <summary>Green.</summary>
    Green,
}

/// <summary>One bar of one meter frame.</summary>
/// <param name="Fraction">The bar's share of its travel, 0 (the floor) to 1 (full height).</param>
/// <param name="Opacity">0…1.</param>
/// <param name="Colour">Its fill.</param>
public readonly record struct MeterBar(double Fraction, double Opacity, BrandColour Colour);

/// <summary>
/// The pill's five-bar meter, as the macOS WaveformView draws it. Listening:
/// blue bars that leap with the voice and fall back slowly, with a per-bar
/// shimmer while speaking and a slow breath in silence. The microphone reports
/// a level about ten times a second; this fills the frames in between, so the
/// bars glide instead of jumping. Transcribing: a gentle chase with the four
/// brand colours travelling across it, the only place they animate. Owner-thread
/// only.
/// </summary>
public sealed class MeterMotion
{
    /// <summary>The number of bars.</summary>
    public const int BarCount = 5;

    /// <summary>
    /// The redraw rate while listening: the fastest term, the shimmer, is under
    /// 5 Hz, so a faster clock buys nothing but UI-thread layout passes (macOS
    /// caps at the same rate for the same reason).
    /// </summary>
    public static readonly TimeSpan ListeningFrame = TimeSpan.FromSeconds(1.0 / 24);

    /// <summary>The redraw rate while transcribing: the chase is under 1 Hz.</summary>
    public static readonly TimeSpan TranscribingFrame = TimeSpan.FromSeconds(1.0 / 12);

    /// <summary>Per-bar reach: the centre bar leads, its neighbours follow.</summary>
    private static readonly double[] Weights = [0.6, 0.88, 1.0, 0.8, 0.55];
    private static readonly double[] Phases = [0.0, 0.9, 1.7, 2.6, 3.4];

    // macOS draws the bars in points between 6 and 38; these are its values as
    // shares of that 32-point travel, so the two meters keep one shape.
    private const double Travel = 32;

    /// <summary>The silent breath, as a share of the bar's travel (macOS: ±2 pt).</summary>
    internal const double BreathDepth = 2 / Travel;

    private const double ChaseCentre = 10 / Travel;
    private const double ChaseDepth = 6 / Travel;
    private const double StillReach = 14 / Travel;
    private const double ChasePeriodSeconds = 1.4;
    private const double SweepPeriodSeconds = 1.2;

    // The macOS smoothing coefficients, per frame at ListeningFrame. They are
    // converted to the actual elapsed time, so a late tick neither stalls the
    // bars nor makes them overshoot.
    private const double Attack = 0.38;
    private const double Release = 0.09;
    private const double ShimmerDepth = 0.35;

    private readonly double[] _smoothed = new double[BarCount];
    private TimeSpan? _last;

    /// <summary>Starts from flat bars, for a new dictation.</summary>
    public void Reset()
    {
        Array.Clear(_smoothed);
        _last = null;
    }

    /// <summary>Advances the listening meter to <paramref name="now"/>.</summary>
    /// <param name="level">The latest microphone level, 0…1.</param>
    /// <param name="now">A monotonic time; only differences between calls matter.</param>
    /// <param name="bars">Receives <see cref="BarCount"/> bars.</param>
    public void Listen(float level, TimeSpan now, Span<MeterBar> bars)
    {
        var frames = _last is { } last ? Math.Max(0, (now - last) / ListeningFrame) : 1;
        _last = now;
        var seconds = now.TotalSeconds;
        var input = Clamp01(level);
        for (var i = 0; i < BarCount; i++)
        {
            var shimmer = Math.Sin((seconds * 2 * Math.PI * (2.4 + (i * 0.55))) + (Phases[i] * 2));
            var target = Clamp01(input * Weights[i] * (1 + (shimmer * ShimmerDepth)));
            var coefficient = target > _smoothed[i] ? Attack : Release;
            _smoothed[i] += (target - _smoothed[i]) * (1 - Math.Pow(1 - coefficient, frames));
            var breath = Math.Sin((seconds * 2 * Math.PI * 0.8) + Phases[i]) * BreathDepth;
            bars[i] = new MeterBar(Clamp01(_smoothed[i] + breath), 1, BrandColour.Blue);
        }
    }

    /// <summary>The transcribing meter at <paramref name="now"/>: a staggered chase under a travelling sweep.</summary>
    /// <param name="now">A monotonic time.</param>
    /// <param name="bars">Receives <see cref="BarCount"/> bars.</param>
    public static void Transcribe(TimeSpan now, Span<MeterBar> bars)
    {
        var seconds = now.TotalSeconds;
        var sweep = (((seconds % SweepPeriodSeconds) + SweepPeriodSeconds) % SweepPeriodSeconds) / SweepPeriodSeconds;
        for (var i = 0; i < BarCount; i++)
        {
            var chase = Math.Sin((seconds * 2 * Math.PI / ChasePeriodSeconds) + Phases[i]);
            var position = (((double)i / BarCount) + sweep) % 1;
            bars[i] = new MeterBar(Clamp01(ChaseCentre + (chase * ChaseDepth)), 1, SweepColour(position));
        }
    }

    /// <summary>
    /// The meter when the user turned animations off: fixed bars that answer
    /// the voice with opacity alone, and a still four-colour row while
    /// transcribing.
    /// </summary>
    /// <param name="level">The microphone level, 0…1 (ignored while transcribing).</param>
    /// <param name="transcribing">Whether the session is past recording.</param>
    /// <param name="bars">Receives <see cref="BarCount"/> bars.</param>
    public static void Still(float level, bool transcribing, Span<MeterBar> bars)
    {
        for (var i = 0; i < BarCount; i++)
        {
            bars[i] = transcribing
                ? new MeterBar(Weights[i] * StillReach, 0.8, (BrandColour)(i % 4))
                : new MeterBar(Weights[i] * StillReach, 0.4 + (Clamp01(level) * 0.6), BrandColour.Blue);
        }
    }

    private static BrandColour SweepColour(double position) => (BrandColour)((int)(position * 4) % 4);

    private static double Clamp01(double value) => double.IsNaN(value) ? 0 : Math.Clamp(value, 0, 1);
}
