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
using System.Numerics;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Audio;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Session;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Transcription.Gguf;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class SpeechDecisionVerificationTests
{
    [Fact]
    public void Rolling_floor_and_session_peak()
    {
        var low = AudioLevelCurve.DbfsFromLevel(0.01f);
        var high = AudioLevelCurve.DbfsFromLevel(0.5f);
        for (int mask = 0; mask < 1024; mask++)
        {
            var meter = new NoiseFloorEstimator(8);
            for (int index = 0; index < 10; index++)
            {
                meter.Ingest((mask & (1 << index)) == 0 ? 0.01f : 0.5f);
                if (index < 7)
                {
                    Assert.Null(meter.MeasuredSnr);
                }
            }
            // .NET 10 BitOperations.PopCount(UInt32), checked 2026-12-26.
            var floor = BitOperations.PopCount((uint)mask >> 2) >= 7 ? high : low;
            Assert.Equal(floor, meter.FloorDb);
            Assert.Equal((mask == 0 ? low : high) - floor, meter.MeasuredSnr);
        }
        var rolling = new NoiseFloorEstimator();
        for (int count = 1; count <= 1201; count++)
        {
            rolling.Ingest(count / 2048f);
            if (count >= 8)
            {
                int n = Math.Min(count, 600);
                int position = count - n + 1 + ((n + 4) / 10);
                Assert.Equal(AudioLevelCurve.DbfsFromLevel(position / 2048f), rolling.FloorDb);
            }
        }
    }

    [Theory(Explicit = true)]
    [InlineData(" ")]
    [InlineData("না")]
    public async Task Every_frame_count_at_the_second_chance_boundary(string answer)
    {
        var token = TestContext.Current.CancellationToken;
        var missed = new List<int>();
        for (int frames = 8000; frames <= 9601; frames++)
        {
            try
            {
                var heard = await TranscriptionRetry.WithSecondChanceAsync(
                    TimeSpan.FromSeconds(frames / 16000.0),
                    _ => Task.FromResult(new EngineTranscript(answer)),
                    _ => Task.FromResult(new EngineTranscript(" words ", IsPartial: true)),
                    text => text == "words", NullLogger.Instance, token);
                Assert.Equal("words", heard.Text);
                Assert.True(heard.IsPartial);
            }
            catch (TranscriptionException e) when (e.Kind == TranscriptionErrorKind.EmptyTranscript)
            {
                missed.Add(frames);
            }
        }
        if (missed.Count > 0)
        {
            Assert.Fail($"Lost {missed.Count} second chances from {missed[0]} to {missed[^1]} frames");
        }
    }

    private sealed class SpeechProbe(short[] expected, string[] fields) : ISpeechDetector, ITranscriptionEngine
    {
        public string ModelId => "script";
        public bool AnswersTheSameTwice => fields[4] == "local";
        public int Detections { get; private set; }
        public int Requests { get; private set; }

        public Task<bool?> ContainsSpeechAsync(float[] samples, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            Detections++;
            Assert.Equal(expected.Select(x => x / 32768f), samples);
            return Task.FromResult<bool?>(fields[2] == "unknown" ? null : fields[2] == "yes");
        }

        public Task<string> TranscribeAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline,
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            Assert.Equal(expected, MemoryMarshal.Cast<byte, short>(upload.Data.Span).ToArray());
            Requests++;
            Assert.InRange(Requests, 1, 2);
            return Task.FromResult(fields[2 + Requests] switch
            {
                "valid" => "  words  ",
                "empty" => " \n ",
                "foreign" => "না",
                "offline" => throw new TranscriptionException(TranscriptionErrorKind.Offline),
                _ => throw new InvalidOperationException("unexpected resend"),
            });
        }
    }

    [Fact(Explicit = true)]
    public async Task Detected_speech_remains_retryable()
    {
        var token = TestContext.Current.CancellationToken;
        var rows = Environment.GetEnvironmentVariable("JOT_SPEECH_CASES")!.Split('\n', StringSplitOptions.RemoveEmptyEntries);
        Assert.Equal(44, rows.Length);
        var violations = new List<string>();
        foreach (var row in rows)
        {
            await ReplayAsync(row, violations, token);
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }

    private static async Task ReplayAsync(string trace, List<string> violations, CancellationToken token)
    {
        var fields = trace.Split(' ');
        Assert.Equal(8, fields.Length);
        int frames = int.Parse(fields[0], CultureInfo.InvariantCulture);
        int magnitude = fields[1] == "loud" ? 2048 : 10;
        var samples = Enumerable.Range(0, frames).Select(i => (short)((i % 97 < 48 ? 1 : -1) * magnitude)).ToArray();
        var probe = new SpeechProbe(samples, fields);
        var clock = new FakeTimeProvider();
        using var handler = new RecordingHandler();
        using var http = new HttpClient(handler);
        var policy = new FakePolicySource();
        policy.Current = policy.Current with { Languages = new SpokenLanguages(["en"]) };
        var dictionary = new FakeDictionary();
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "", clock), dictionary, policy, clock);
        var service = new EngineTranscriptionService(probe, new RawPcmEncoder(), cleanup, policy, dictionary, () => false, clock);
        var gated = new SpeechGatedTranscriptionService(service, probe, () => fields[2] != "off");
        using var h = new CoordinatorHarness(transcriptionOverride: gated,
            currentProvider: () => probe.AnswersTheSameTwice ? TranscriptionProvider.Gguf : TranscriptionProvider.OpenAI);
        var db = new HistoryStore(new FileLayout(h.Sandbox), time: h.Time);
        h.Coordinator.SessionUpdated += (_, e) => db.IndexIfPresent(e.Meta, e.Folder);
        h.Coordinator.SessionDiscarded += (_, e) => db.Delete(DictationRecord.RecordId(e.SessionId), removeFolder: false);
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        var path = FileLayout.AudioPcm(folder);
        using (var writer = new PcmFileWriter(path))
        {
            writer.Write(samples);
            h.Capture.Result = new(writer.FramesWritten, writer.Duration, [], writer.PeakLevel, writer.HasMeasuredPeak);
        }
        h.Handle(HotkeyIntent.Finalize);
        // File reads can complete on a pool thread. Pump the owner without
        // advancing the session clock or sleeping on the wall clock.
        for (int i = 0; i < 100_000 && !h.State.IsTerminal; i++)
        {
            token.ThrowIfCancellationRequested();
            h.Pump();
            await Task.Yield();
        }
        Assert.True(h.State.IsTerminal, trace);
        Assert.Empty(handler.Requests);
        var before = db.Records();
        db.Reindex();
        var rows = db.Records();
        Assert.Equal(before.Count, rows.Count);
        bool file = File.Exists(path);
        if (file)
        {
            var pcm = await File.ReadAllBytesAsync(path, token);
            Assert.Equal(samples, MemoryMarshal.Cast<byte, short>(pcm).ToArray());
        }
        bool kept = fields[7] != "discard";
        var row = rows.SingleOrDefault();
        bool correct = fields[7] switch
        {
            "keep" => h.State is DictationState.Failed { Failure: DictationFailure.Validation }
                && row is { Status: SessionStatus.Failed, ErrorCode: "empty" } && db.RetryableRecords().Count == 0,
            "queue" => h.State is DictationState.Done { Outcome: DictationOutcome.QueuedForRetry }
                && row is { ErrorCode: "offline" },
            "insert" => h.State is DictationState.Done { Outcome: DictationOutcome.Inserted }
                && row is { RawTranscript: "words" },
            "discard" => h.State is DictationState.Done { Outcome: DictationOutcome.Silent },
            _ => throw new InvalidOperationException(trace),
        };
        if (!correct || h.Discarded.Count != (kept ? 0 : 1) || file != kept || rows.Count != (kept ? 1 : 0)
            || probe.Detections != int.Parse(fields[5], CultureInfo.InvariantCulture)
            || probe.Requests != int.Parse(fields[6], CultureInfo.InvariantCulture)
            || h.Inserter.InsertedText != (fields[7] == "insert" ? "words" : null))
        {
            violations.Add($"{trace}, detections={probe.Detections}, requests={probe.Requests}, state={h.State}, rows={rows.Count}, audio={file}");
        }
    }
}
