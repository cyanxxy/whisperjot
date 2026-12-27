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

using WhisperJot.Core.Audio;
using WhisperJot.Core.History;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class LongClipVerificationTests
{
    [Fact]
    public void Partition_boundaries_and_latest_quiet_tie()
    {
        for (var n = 0; n <= 128; n++)
        {
            var samples = Enumerable.Repeat(0.25f, n).ToArray();
            for (var window = 1; window <= 96; window++)
            {
                var cursor = 0;
                foreach (var piece in LongClip.Pieces(samples, window))
                {
                    var (offset, length) = piece.GetOffsetAndLength(n);
                    Assert.Equal(cursor, offset);
                    Assert.InRange(length, 1, window);
                    cursor += length;
                }
                Assert.Equal(n, cursor);
            }
        }
        foreach (var window in new[] { 24_000, 32_001, 159_999, 160_000, 160_001, 480_000, 560_000 })
        {
            var start = window - Math.Min(window / 2, 80_000);
            foreach (var gap in new[] { 0, 1, 1_599, 1_600, 3_200 })
            {
                var samples = Enumerable.Repeat(0.25f, window + 1).ToArray();
                var last = window - 1_600 - gap;
                Array.Clear(samples, start, 1_600);
                Array.Clear(samples, last, 1_600);
                var cut = last + 800;
                Assert.Equal<Range>([0..cut, cut..samples.Length], LongClip.Pieces(samples, window));
            }
        }
    }

    [Fact(Explicit = true)]
    public void Every_three_piece_and_single_split_outcome()
    {
        var input = Environment.GetEnvironmentVariable("JOT_CLIP_CASES");
        Assert.NotNull(input);
        var cases = input.Split('\n');
        Assert.Equal(225, cases.Length);
        // Keep energy constant and identify each piece by the signs of its
        // first two samples. Ties should pick the last candidate.
        var joined = Enumerable.Repeat(0.25f, 70_400).ToArray();
        joined[23_200] = -0.25f;
        joined[46_401] = -0.25f;
        var split = Enumerable.Repeat(0.25f, 320_000).ToArray();
        split[199_200] = -0.25f;
        foreach (var line in cases)
        {
            var fields = line.Split(' ');
            var joining = fields[0] == "join";
            var script = fields[1];
            var index = 0;
            var sizes = new List<int>();
            var ordered = true;
            var padded = true;
            ClipRun Decode(float[] piece)
            {
                if (!joining && piece.Length == split.Length)
                {
                    return new ClipRun(fields[0], true);
                }
                var i = index++;
                sizes.Add(piece.Length);
                ordered &= (piece[0] < 0) == (i == 1) && (piece[1] < 0) == (i == 2);
                if (joining && i < 2)
                {
                    padded &= piece.AsSpan(^800).IndexOfAnyExcept(0f) < 0;
                }
                return script[i] switch
                {
                    'C' or 'P' => new ClipRun("abc"[i].ToString(), script[i] == 'P'),
                    'E' => new ClipRun("", false),
                    'X' => throw new OperationCanceledException(),
                    'F' => throw new InvalidOperationException("scripted decoder failure"),
                    _ => throw new InvalidDataException(line),
                };
            }

            string observed;
            try
            {
                var result = LongClip.Transcribe(joining ? joined : split, joining ? 24_000 : null, Decode);
                observed = (result.StoppedEarly ? "partial:" : "complete:") + result.Text.Replace(' ', '_');
            }
            catch (OperationCanceledException)
            {
                observed = "cancel";
            }
            catch (InvalidOperationException failure) when (failure.Message == "scripted decoder failure")
            {
                observed = "failure";
            }
            Assert.True(observed == fields[2], $"{line}, got {observed}");
            var cancelled = script.IndexOf('X', StringComparison.Ordinal);
            Assert.Equal(cancelled < 0 ? script.Length : cancelled + 1, index);
            Assert.True(ordered && padded, line);
            for (var i = 0; i < sizes.Count; i++)
            {
                Assert.Equal(joining ? 24_000 : i == 0 ? 199_200 : 120_800, sizes[i]);
            }
        }
    }

    [Fact]
    public void Recovery_budget_accounts_for_later_pieces_at_each_depth()
    {
        var samples = Enumerable.Repeat(0.25f, 960_000).ToArray();
        for (var mask = 0; mask < 8; mask++)
        {
            var budget = new List<int>();
            var counts = new List<int>();
            var result = LongClip.Transcribe(samples, null, piece =>
            {
                counts.Add(piece.Length);
                return new ClipRun("x", piece.Length >= 320_000);
            }, remaining =>
            {
                var allow = (mask & (1 << budget.Count)) != 0;
                budget.Add(remaining);
                return allow;
            });
            var expected = new List<int> { 960_000 };
            if ((mask & 1) != 0)
            {
                expected.Add(519_200);
                if ((mask & 2) != 0)
                {
                    expected.AddRange([298_800, 220_400]);
                }
                expected.Add(440_800);
                if ((mask & 4) != 0)
                {
                    expected.AddRange([259_600, 181_200]);
                }
            }
            Assert.Equal(expected, counts);
            Assert.Equal<int>((mask & 1) == 0 ? [960_000] : [960_000, 960_000, 440_800], budget);
            Assert.Equal(mask != 7, result.StoppedEarly);
        }
    }
}

public sealed class PartialHistoryVerificationTests : RetryFixture
{
    private sealed class ScriptedRuntime(bool missMiddle) : ILocalSpeechRuntime
    {
        public Task<ClipRun> TranscribeAsync(GgufModel model, float[] samples, IReadOnlyList<string> vocabulary,
            string? language, TimeSpan budget, CancellationToken cancellationToken)
        {
            Assert.Equal(960_000, samples.Length);
            string[] words = ["first", missMiddle ? "" : "middle", "last"];
            var index = 0;
            return Task.FromResult(LongClip.Transcribe(samples, 400_000, _ => new ClipRun(words[index++], false)));
        }
    }

    [Fact]
    public async Task Missing_voiced_piece_preserves_audio_until_complete_retry()
    {
        var token = TestContext.Current.CancellationToken;
        using var sandbox = new ModelSandbox();
        sandbox.Write(sandbox.Installed, sandbox.Bytes);
        var folder = MakeRow(SessionStatus.Failed, audio: false);
        var path = FileLayout.AudioPcm(folder);
        using (var writer = new PcmFileWriter(path))
        {
            writer.Write(Enumerable.Repeat((short)8192, 960_000).ToArray());
        }
        var original = await File.ReadAllBytesAsync(path, token);
        using var handler = new RecordingHandler();
        using var http = new HttpClient(handler);
        var policy = new FakePolicySource();
        var dictionary = new FakeDictionary();
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "", Clock), dictionary, policy, Clock);
        foreach (var missing in new[] { true, false })
        {
            var engine = new LocalModelEngine(() => sandbox.Model, _ => null, sandbox.Root, new ScriptedRuntime(missing), Clock);
            var service = new EngineTranscriptionService(engine, new RawPcmEncoder(), cleanup, policy, dictionary, () => false, Clock);
            using var queue = new RetryQueue(Store, service, Network, () => -1, () => TranscriptionProvider.Gguf, Clock);
            var outcome = await queue.RetrySingleAsync(Record(folder), token);
            Assert.Equal(missing ? RetryOutcome.RecoveredPartly : RetryOutcome.Recovered, outcome);
            Store.Reindex();
            var saved = Assert.Single(Store.Records());
            Assert.Equal(missing ? "first last" : "first middle last", saved.RawTranscript);
            Assert.Equal(missing, saved.IsPartial);
            if (missing)
            {
                Assert.Equal(original, await File.ReadAllBytesAsync(path, token));
            }
            else
            {
                Assert.False(File.Exists(path));
            }
        }
        Assert.Empty(handler.Requests);
    }

    [Fact]
    public Task Accepted_retries_survive_reindex() => CheckRetryAsync(false, TestContext.Current.CancellationToken);

    [Fact(Explicit = true)]
    public Task Accepted_retries_survive_refused_metadata_write() => CheckRetryAsync(true, TestContext.Current.CancellationToken);

    private async Task CheckRetryAsync(bool refuseWrite, CancellationToken token)
    {
        var violations = new List<string>();
        foreach (var days in new[] { -1, 0 })
        {
            RetentionDays = days;
            using var queue = MakeQueue();
            foreach (var old in new[] { "absent", "partial", "complete" })
            {
                foreach (var partial in new[] { true, false })
                {
                    var folder = MakeRow(old == "absent" ? SessionStatus.Failed : SessionStatus.Inserted,
                        code: old == "partial" ? SessionMeta.PartialTranscriptCode : null,
                        transcript: old == "absent" ? null : "old");
                    var row = Record(folder);
                    Stub.Answer(folder, () => new TranscriptionResult("new words", "New words.", "stub", partial));
                    var blocked = FileLayout.MetaJson(folder) + ".tmp";
                    if (refuseWrite)
                    {
                        Directory.CreateDirectory(blocked);
                    }
                    var outcome = await queue.RetrySingleAsync(row, token);
                    if (refuseWrite)
                    {
                        Directory.Delete(blocked);
                    }
                    if (refuseWrite && !(partial && old == "complete"))
                    {
                        Assert.Equal(RetryOutcome.SaveFailed, outcome);
                    }
                    var accepted = outcome is RetryOutcome.Recovered or RetryOutcome.RecoveredPartly;
                    if (!refuseWrite)
                    {
                        Assert.Equal(!(partial && old == "complete"), accepted);
                    }
                    var expected = accepted ? "new words" : row.RawTranscript;
                    var flagged = accepted ? partial : row.IsPartial;
                    Assert.Equal(expected, Store.Find(row.Id)?.RawTranscript);
                    var audio = File.Exists(FileLayout.AudioPcm(folder));
                    Store.Reindex();
                    var saved = Store.Find(row.Id);
                    if (saved?.RawTranscript != expected || saved?.IsPartial != flagged || audio != (partial || refuseWrite || days == 0))
                    {
                        violations.Add($"days={days}, old={old}, partial={partial}, outcome={outcome}, " +
                            $"after reindex={saved?.RawTranscript ?? "none"}, audio={audio}");
                    }
                    Assert.Equal(HistoryDeletion.Deleted, Store.Delete(row.Id, true));
                }
            }
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }
}
