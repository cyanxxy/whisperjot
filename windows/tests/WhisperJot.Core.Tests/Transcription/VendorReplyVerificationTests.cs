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
using System.Net;
using System.Text;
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

namespace WhisperJot.Core.Tests.Transcription;

public sealed class VendorReplyVerificationTests
{
    private static string PathFor(string name) =>
        Path.Combine(Environment.GetEnvironmentVariable("JOT_VENDOR_CASES") ?? throw new InvalidOperationException(), name);

    private static byte[] Bytes(string encoded) => encoded == "-" ? [] : Convert.FromBase64String(encoded);

    // One JSON text per buffered response (RFC 8259 section 2). Azure
    // transcription 2025-10-15 ChannelCombinedPhrases, reviewed 2026-12-26.
    private static (string Kind, string Text) Parse(string vendor, int status, byte[] body)
    {
        try
        {
            if (status != 200)
            {
                throw vendor switch
                {
                    "microsoft" => MicrosoftApi.HttpError(status, body, "fixture"),
                    "meta" => MetaApi.HttpError(status, body, "fixture"),
                    "openAI" => OpenAIApi.HttpError(status, body, "fixture"),
                    "openRouter" => OpenRouterApi.HttpError(status, body, "fixture"),
                    "elevenLabs" => ElevenLabsApi.HttpError(status, body, "fixture"),
                    "xai" => GrokApi.HttpError(status, body, "fixture"),
                    _ => throw new InvalidDataException(vendor),
                };
            }
            string text = vendor switch
            {
                "microsoft" => MicrosoftApi.ExtractText(body),
                "meta" => MetaApi.ExtractTranscript(body),
                "openAI" => OpenAIApi.ExtractText(body),
                "openRouter" => OpenRouterApi.ExtractText(body),
                "elevenLabs" => ElevenLabsApi.ExtractText(body),
                "xai" => GrokApi.ExtractText(body),
                _ => throw new InvalidDataException(vendor),
            };
            return ("ok", text);
        }
        catch (TranscriptionException e)
        {
            return (FailureMapping.From(e).ErrorCode, "");
        }
    }

    [Theory(Explicit = true)]
    [InlineData("valid", 108)]
    [InlineData("shape", 66)]
    [InlineData("cut", 124)]
    [InlineData("phrases", 400)]
    [InlineData("tail", 36)]
    [InlineData("status", 2400)]
    public void Only_complete_replies_count_as_success(string group, int size)
    {
        int cases = 0, missing = 0, unexpectedText = 0;
        var errors = new List<string>();
        foreach (var line in File.ReadLines(PathFor("parse.tsv")))
        {
            var fields = line.Split('\t');
            if (fields[1] != group) { continue; }
            cases++;
            int status = int.Parse(fields[2], CultureInfo.InvariantCulture);
            var (kind, text) = Parse(fields[0], status, Bytes(fields[3]));
            string expected = Encoding.UTF8.GetString(Bytes(fields[5]));
            if (kind != fields[4] || !string.Equals(text, expected, StringComparison.Ordinal))
            {
                if (kind == "ok" && string.IsNullOrWhiteSpace(text)) { missing++; }
                if (!string.IsNullOrWhiteSpace(text)) { unexpectedText++; }
                errors.Add($"{fields[0]} {status} {fields[4]}->{kind}");
            }
        }
        Assert.Equal(size, cases);
        Assert.True(errors.Count == 0,
            $"parse {group} {errors.Count}/{cases}, empty={missing}, words={unexpectedText}. {string.Join(" | ", errors.Take(5))}");
    }

    private static (ITranscriptionEngine Engine, IAudioEncoder Encoder) MakeEngine(TranscriptionProvider provider, HttpClient http)
    {
        static string? FixtureKey() => "fixture";
        return provider switch
        {
            TranscriptionProvider.OpenAI => (new OpenAIEngine(http, FixtureKey), new FlacEncoder()),
            TranscriptionProvider.Microsoft => (new MicrosoftEngine(http, FixtureKey, () => "fixture", () => true), new FlacEncoder()),
            TranscriptionProvider.ElevenLabs => (new ElevenLabsEngine(http, FixtureKey, () => true), new FlacEncoder()),
            TranscriptionProvider.Xai => (new GrokEngine(http, FixtureKey, () => true), new FlacEncoder()),
            TranscriptionProvider.Meta => (new MetaEngine(http, FixtureKey), new WavEncoder()),
            TranscriptionProvider.OpenRouter => (new OpenRouterEngine(http, FixtureKey), new OpenRouterEncoder(() => OpenRouterApi.DefaultModel)),
            _ => throw new InvalidOperationException(),
        };
    }

    [Theory(Explicit = true)]
    [InlineData("controls", 48)]
    [InlineData("media", 12)]
    [InlineData("tail", 12)]
    [InlineData("phrases", 16)]
    public async Task History_and_insertion_use_only_a_complete_reply(string group, int size)
    {
        var token = TestContext.Current.CancellationToken;
        var lines = await File.ReadAllLinesAsync(PathFor("sessions.tsv"), token);
        var scripts = lines.Where(line => line.Split('\t')[5] == group).ToArray();
        Assert.Equal(size, scripts.Length);
        var errors = new List<string>();
        foreach (var line in scripts)
        {
            await ReplayAsync(line, errors, token);
        }
        Assert.True(errors.Count == 0, $"sessions {group} {errors.Count}/{size}. {string.Join(" | ", errors)}");
    }

    private static async Task ReplayAsync(string line, List<string> errors, CancellationToken token)
    {
        var fields = line.Split('\t');
        Assert.True(TranscriptionProviderInfo.TryParse(fields[0], out var provider));
        int frames = int.Parse(fields[2], CultureInfo.InvariantCulture);
        using var handler = new RecordingHandler();
        var replies = fields[3].Split(',');
        // Repeat the last reply if the client makes an unexpected request.
        // Diagnose the actual status mapping as well as the extra send.
        foreach (var reply in replies.Concat(Enumerable.Repeat(replies[^1], fields[5] == "media" ? 16 : 1)))
        {
            var parts = reply.Split(':');
            var status = (HttpStatusCode)int.Parse(parts[0], CultureInfo.InvariantCulture);
            handler.Respond(status, Encoding.UTF8.GetString(Bytes(parts[1])));
        }
        using var http = new HttpClient(handler);
        var (engine, encoder) = MakeEngine(provider, http);
        var clock = new FakeTimeProvider();
        var policy = new FakePolicySource();
        var dictionary = new FakeDictionary();
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "", clock), dictionary, policy, clock);
        var service = new EngineTranscriptionService(engine, encoder, cleanup, policy, dictionary, () => false, clock);
        using var h = new CoordinatorHarness(transcriptionOverride: service, currentProvider: () => provider);
        var store = new HistoryStore(new FileLayout(h.Sandbox), time: h.Time);
        h.Coordinator.SessionUpdated += (_, e) =>
        {
            store.IndexIfPresent(e.Meta, e.Folder);
            RetentionPolicy.PurgeAudioIfNeverKeep(e.Meta, e.Folder, RetentionPolicy.NeverKeep, NullLogger.Instance);
        };
        h.Coordinator.SessionDiscarded += (_, e) => store.Delete(DictationRecord.RecordId(e.SessionId), removeFolder: false);
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        string path = FileLayout.AudioPcm(h.Coordinator.ActiveSessionFolder!);
        using (var writer = new PcmFileWriter(path))
        {
            var samples = Enumerable.Range(0, frames).Select(i => (short)(i % 80 < 40 ? 6000 : -6000)).ToArray();
            writer.Write(samples);
            h.Capture.Result = new(writer.FramesWritten, writer.Duration, [], writer.PeakLevel, writer.HasMeasuredPeak);
        }
        h.Handle(HotkeyIntent.Finalize);
        long start = TimeProvider.System.GetTimestamp();
        while (!h.State.IsTerminal && TimeProvider.System.GetElapsedTime(start) < TimeSpan.FromSeconds(6))
        {
            token.ThrowIfCancellationRequested();
            h.Pump();
            clock.Advance(TimeSpan.FromMilliseconds(50));
            await Task.Yield();
        }
        Assert.True(h.State.IsTerminal, fields[1]);
        store.Reindex();
        var row = store.Records().SingleOrDefault();
        bool audio = File.Exists(path);
        bool insert = fields[4] == "insert";
        bool correct = insert
            ? row is { Status: SessionStatus.Inserted, RawTranscript: "complete words", DisplayText: "complete words", IsPartial: false }
                && h.Inserter.InsertedText == "complete words" && !audio
            : row is { Status: SessionStatus.Failed, RawTranscript: null } && row.ErrorCode == fields[4]
                && h.Inserter.InsertedText is null && audio;
        int initial = handler.Requests.Count;
        if (fields[5] == "media")
        {
            using var queue = new RetryQueue(store, service, new History.FakeNetwork(),
                () => RetentionPolicy.NeverKeep, () => provider, h.Time);
            for (int i = 0; i < 7; i++)
            {
                var drain = queue.DrainAsync(DrainTrigger.NetworkRestored, token);
                var limit = TimeProvider.System.GetTimestamp();
                while (!drain.IsCompleted && TimeProvider.System.GetElapsedTime(limit) < TimeSpan.FromSeconds(6))
                {
                    token.ThrowIfCancellationRequested();
                    clock.Advance(TimeSpan.FromMilliseconds(50));
                    await Task.Yield();
                }
                await drain.WaitAsync(TimeSpan.FromSeconds(1), token);
            }
            Assert.True(File.Exists(path));
        }
        if (!correct || handler.Requests.Count != replies.Length)
        {
            errors.Add($"{fields[0]} {fields[1]} {frames} calls={initial}->{handler.Requests.Count} text={h.Inserter.InsertedText} "
                + $"row={row?.Status}/{row?.ErrorCode} after={store.Records().SingleOrDefault()?.ErrorCode} audio={audio}");
        }
    }
}
