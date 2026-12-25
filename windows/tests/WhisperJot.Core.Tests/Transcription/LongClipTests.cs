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

using System.Globalization;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>Where long clips are cut and how a decode that stopped early is recovered, replayed from the macOS-generated vector.</summary>
public sealed class LongClipTests
{
    private sealed record Vector(IReadOnlyList<WindowCase> Windows, IReadOnlyList<CutCase> Cuts, IReadOnlyList<RecoveryCase> Recoveries);

    public sealed record Stretch(int Samples, float Level);

    public sealed record WindowCase(string Architecture, long ReportedMilliseconds, int? Samples);

    public sealed record CutCase(string Name, IReadOnlyList<Stretch> Clip, int Window, IReadOnlyList<int> Pieces)
    {
        public override string ToString() => Name;
    }

    public sealed record RecoveryCase(
        string Name, IReadOnlyList<Stretch> Clip, int? Window, int StopsAbove, string Partial, string Text, bool StoppedEarly)
    {
        public override string ToString() => Name;
    }

    private static Vector Load() => SharedVectors.Load<Vector>("long-clip.json");

    public static TheoryData<WindowCase> Windows() => [.. Load().Windows];

    public static TheoryData<CutCase> Cuts() => [.. Load().Cuts];

    public static TheoryData<RecoveryCase> Recoveries() => [.. Load().Recoveries];

    private static float[] Samples(IReadOnlyList<Stretch> clip) =>
        [.. clip.SelectMany(stretch => Enumerable.Range(0, stretch.Samples).Select(i => i % 2 == 0 ? stretch.Level : -stretch.Level))];

    [Theory]
    [MemberData(nameof(Windows))]
    public void The_window_matches_macOS(WindowCase vector)
    {
        ArgumentNullException.ThrowIfNull(vector);

        Assert.Equal(vector.Samples, LongClip.WindowSamples(vector.Architecture, vector.ReportedMilliseconds));
    }

    [Theory]
    [MemberData(nameof(Cuts))]
    public void The_cuts_match_macOS(CutCase vector)
    {
        ArgumentNullException.ThrowIfNull(vector);
        var samples = Samples(vector.Clip);

        var pieces = LongClip.Pieces(samples, vector.Window);

        Assert.Equal(vector.Pieces, pieces.Select(piece => piece.GetOffsetAndLength(samples.Length).Length));
    }

    [Theory]
    [MemberData(nameof(Recoveries))]
    public void The_recovery_matches_macOS(RecoveryCase vector)
    {
        ArgumentNullException.ThrowIfNull(vector);

        var result = LongClip.Transcribe(Samples(vector.Clip), vector.Window, piece => piece.Length > vector.StopsAbove
            ? new ClipRun(vector.Partial, StoppedEarly: true)
            : new ClipRun(piece.Length.ToString(CultureInfo.InvariantCulture), StoppedEarly: false));

        Assert.Equal(new ClipRun(vector.Text, vector.StoppedEarly), result);
    }

    private static readonly float[] s_minute = [.. Enumerable.Repeat(0.25f, 60 * 16_000)];

    private const int Window = 25 * 16_000;

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void Splitting_never_costs_words(bool halvesStopEarly)
    {
        var result = LongClip.Transcribe(s_minute, window: null, piece => piece.Length == s_minute.Length
            ? new ClipRun("everything it heard the first time, which was most of the minute", StoppedEarly: true)
            : new ClipRun("Thank you.", halvesStopEarly));

        Assert.Equal(new ClipRun("everything it heard the first time, which was most of the minute", StoppedEarly: true), result);
    }

    [Theory]
    [InlineData(0.25f, true)]
    [InlineData(0.002f, false)] // a pause, not a missed sentence
    public void Nothing_for_a_piece_someone_spoke_in_is_a_hole(float level, bool hole)
    {
        float[] clip = [.. Enumerable.Repeat(0.25f, Window - (5 * 16_000)), .. Enumerable.Repeat(level, Window)];
        var calls = 0;

        var result = LongClip.Transcribe(clip, Window, _ => new ClipRun(calls++ == 0 ? "first" : "", StoppedEarly: false));

        Assert.Equal(new ClipRun("first", hole), result);
    }

    [Fact]
    public void A_failed_recovery_keeps_what_the_first_decode_heard()
    {
        var result = LongClip.Transcribe(s_minute, window: null, piece => piece.Length == s_minute.Length
            ? new ClipRun("forty words", StoppedEarly: true)
            : throw new InvalidOperationException());

        Assert.Equal(new ClipRun("forty words", StoppedEarly: true), result);
    }

    [Fact]
    public void A_failed_piece_costs_only_its_own_words()
    {
        var calls = 0;

        var result = LongClip.Transcribe(s_minute, Window, _ => ++calls == 2
            ? throw new InvalidOperationException()
            : new ClipRun($"piece {calls}", StoppedEarly: false));

        Assert.Equal(new ClipRun("piece 1 piece 3", StoppedEarly: true), result);
    }

    [Fact]
    public void A_clip_whose_every_piece_fails_is_a_failure() =>
        Assert.Throws<InvalidOperationException>(() => LongClip.Transcribe(s_minute, Window, _ => throw new InvalidOperationException()));

    [Theory]
    [InlineData(null)]
    [InlineData(Window)]
    public void Cancellation_is_not_swallowed(int? window)
    {
        var calls = 0;

        Assert.Throws<OperationCanceledException>(() => LongClip.Transcribe(s_minute, window, _ => ++calls > 1
            ? throw new OperationCanceledException()
            : new ClipRun("words", StoppedEarly: true)));
    }

    [Fact]
    public void A_recovery_that_cannot_be_afforded_is_not_started()
    {
        var asked = new List<int>();

        var result = LongClip.Transcribe(
            s_minute, Window, _ => new ClipRun("words", StoppedEarly: true),
            canAfford: remaining =>
            {
                asked.Add(remaining);
                return false;
            });

        Assert.Equal(new ClipRun("words words words", StoppedEarly: true), result);
        Assert.Equal(s_minute.Length, asked[0]); // the later pieces count too
    }
}
