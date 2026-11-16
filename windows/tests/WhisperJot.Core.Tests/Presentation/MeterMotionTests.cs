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

using WhisperJot.Core.Presentation;

namespace WhisperJot.Core.Tests.Presentation;

public sealed class MeterMotionTests
{
    private const int Centre = 2;

    /// <summary>Ticks at the listening frame rate for <paramref name="duration"/>, returning the last frame.</summary>
    private static MeterBar[] Run(MeterMotion motion, float level, ref TimeSpan now, TimeSpan duration)
    {
        var bars = new MeterBar[MeterMotion.BarCount];
        var end = now + duration;
        while (now < end)
        {
            now += MeterMotion.ListeningFrame;
            motion.Listen(level, now, bars);
        }
        return bars;
    }

    [Fact]
    public void Bars_leap_with_the_voice_and_fall_back_slowly()
    {
        var motion = new MeterMotion();
        var now = TimeSpan.Zero;

        var speaking = Run(motion, 1f, ref now, TimeSpan.FromSeconds(1))[Centre].Fraction;
        Assert.True(speaking > 0.55, $"speech should lift the centre bar near the top, got {speaking}");

        var justStopped = Run(motion, 0f, ref now, TimeSpan.FromSeconds(0.25))[Centre].Fraction;
        Assert.True(justStopped > speaking * 0.4, $"a pause should not drop the bars at once, got {justStopped}");

        var silent = Run(motion, 0f, ref now, TimeSpan.FromSeconds(3));
        Assert.All(silent, bar => Assert.True(bar.Fraction <= MeterMotion.BreathDepth + 0.01, $"silence should settle to the breath, got {bar.Fraction}"));
    }

    [Fact]
    public void A_late_tick_catches_up_instead_of_stalling()
    {
        // The UI thread can be busy for a moment; the bars must still reach the voice.
        var motion = new MeterMotion();
        var bars = new MeterBar[MeterMotion.BarCount];
        motion.Listen(1f, TimeSpan.Zero, bars);
        motion.Listen(1f, TimeSpan.FromSeconds(0.5), bars);

        Assert.True(bars[Centre].Fraction > 0.55, $"got {bars[Centre].Fraction}");
    }

    [Fact]
    public void Every_frame_stays_within_the_bar_even_for_bad_input()
    {
        // A negative Height throws in XAML, so the pill depends on this.
        var motion = new MeterMotion();
        var bars = new MeterBar[MeterMotion.BarCount];
        float[] levels = [float.NaN, -1f, 5f, float.PositiveInfinity, 0.5f];
        TimeSpan[] times = [TimeSpan.Zero, TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(0.5), TimeSpan.FromHours(1), TimeSpan.FromHours(1)];
        for (var i = 0; i < levels.Length; i++)
        {
            motion.Listen(levels[i], times[i], bars);
            AssertDrawable(bars);
            MeterMotion.Transcribe(times[i] - TimeSpan.FromSeconds(3), bars);
            AssertDrawable(bars);
            MeterMotion.Still(levels[i], transcribing: false, bars);
            AssertDrawable(bars);
        }
    }

    [Fact]
    public void A_new_dictation_starts_from_flat_bars()
    {
        var motion = new MeterMotion();
        var now = TimeSpan.Zero;
        Run(motion, 1f, ref now, TimeSpan.FromSeconds(1));

        motion.Reset();
        var first = new MeterBar[MeterMotion.BarCount];
        motion.Listen(0f, now + TimeSpan.FromSeconds(10), first);

        Assert.All(first, bar => Assert.True(bar.Fraction <= MeterMotion.BreathDepth + 0.01, $"got {bar.Fraction}"));
    }

    [Fact]
    public void Listening_is_blue_and_only_transcribing_sweeps_the_brand_colours()
    {
        var motion = new MeterMotion();
        var now = TimeSpan.Zero;
        Assert.All(Run(motion, 0.8f, ref now, TimeSpan.FromSeconds(1)), bar => Assert.Equal(BrandColour.Blue, bar.Colour));

        // Over one sweep, every colour reaches the centre bar: the colours travel.
        var bars = new MeterBar[MeterMotion.BarCount];
        var seen = new HashSet<BrandColour>();
        for (var t = TimeSpan.Zero; t < TimeSpan.FromSeconds(1.2); t += MeterMotion.TranscribingFrame)
        {
            MeterMotion.Transcribe(t, bars);
            seen.Add(bars[Centre].Colour);
            Assert.All(bars, bar => Assert.InRange(bar.Fraction, 0.05, 0.6)); // a chase, not a level
        }
        Assert.Equal(4, seen.Count);
    }

    [Fact]
    public void With_animations_off_the_bars_hold_still_and_answer_with_opacity()
    {
        var quiet = new MeterBar[MeterMotion.BarCount];
        var loud = new MeterBar[MeterMotion.BarCount];
        MeterMotion.Still(0.1f, transcribing: false, quiet);
        MeterMotion.Still(0.9f, transcribing: false, loud);

        for (var i = 0; i < MeterMotion.BarCount; i++)
        {
            Assert.Equal(quiet[i].Fraction, loud[i].Fraction);
            Assert.True(loud[i].Opacity > quiet[i].Opacity);
        }
    }

    private static void AssertDrawable(MeterBar[] bars) => Assert.All(bars, bar =>
    {
        Assert.InRange(bar.Fraction, 0, 1);
        Assert.InRange(bar.Opacity, 0, 1);
        Assert.True(Enum.IsDefined(bar.Colour), $"colour {bar.Colour}");
    });
}
