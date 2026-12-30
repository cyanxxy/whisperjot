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

using System.Net;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Tests.Session;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class CleanupVerificationTests
{
    // Gemini generateContent response, candidates[].content.parts[].text,
    // finishReason STOP, reviewed 2026-12-30. RecordingHandler never opens a connection.
    private static void Reply(RecordingHandler handler, string answer)
    {
        const string Envelope = """{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"REPLY"}]}}]}""";
        Assert.DoesNotContain('"', answer);
        Assert.DoesNotContain('\\', answer);
        handler.Respond(HttpStatusCode.OK, Envelope.Replace("REPLY", answer, StringComparison.Ordinal));
    }

    [Theory]
    [InlineData("""{"candidates":[{"content":{"parts":[{"text":"Helo world."}]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"Helo world."}]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"UNKNOWN","content":{"parts":[{"text":"Helo world."}]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"SAFETY","content":{"parts":[{"text":"Helo world."}]}}]}""")]
    [InlineData("""{"promptFeedback":{"blockReason":"SAFETY"},"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Helo world."}]}}]}""")]
    [InlineData("""{"error":{"message":"failed"},"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Helo world."}]}}]}""")]
    [InlineData("""{"errors":[{}],"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Helo world."}]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"STOP"}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"STOP","content":{"parts":[]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"  "}]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"CLEAN:"}]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Helo world."},null]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Helo world."},{"text":7}]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Helo world.\uD800"}]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"STOP","content":{"parts":[{"thought":true,"text":"Helo world."}]}}]}""")]
    [InlineData("""{"candidates":[{"finishReason":"STOP","content":{"parts":[{"thought":"false","text":"Helo world."}]}}]}""")]
    public async Task Unavailable_cleanup_preserves_local_corrections_without_a_gate_trip_or_model_suffix(string body)
    {
        using var temp = new TempLayout();
        var clock = new FakeTimeProvider();
        using var settings = new SettingsStore(temp.Layout, clock);
        settings.SetSmartCleanupPass(true);
        using var handler = new RecordingHandler().Respond(HttpStatusCode.OK, body);
        using var http = new HttpClient(handler);
        var dictionary = new FakeDictionary();
        dictionary.Rules.Add(new ReplacementRule("helo", "hello"));
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "fixture", clock), dictionary, settings, clock);
        var service = new EngineTranscriptionService(new FakeEngine().Answer("helo world"), new FakeEncoder(),
            cleanup, settings, dictionary, () => true, clock);

        var result = await service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), DictationContext.Empty,
            TestContext.Current.CancellationToken);

        Assert.Single(handler.Requests);
        Assert.Equal(new TranscriptionResult("helo world", "hello world", "fake-model"), result);
        Assert.Empty(settings.Current.GateTrips);
    }

    [Fact]
    public async Task Numeric_substitutions_do_not_reach_the_cursor()
    {
        string[] quantities = ["17", "-17", "1.7", "170", "17%", "$17", "€17", "17.50"];
        var violations = new List<string>();
        var pairs = from raw in quantities from answer in quantities select (raw, answer);
        foreach (var (raw, answer) in pairs)
        {
            await ReplayAsync($"The reported value is {raw} today.", $"The reported value is {answer} today.",
                violations, TestContext.Current.CancellationToken);
        }
        Assert.True(violations.Count == 0, $"{violations.Count} of 64. " + string.Join(" | ", violations.Take(3)));
    }

    [Fact]
    public async Task Removing_one_of_several_negations_is_still_loss()
    {
        var violations = new List<string>();
        var cases = from word in new[] { "not", "never" }
                    from original in Enumerable.Range(0, 8)
                    from kept in Enumerable.Range(0, 8)
                    where (kept & original) == kept
                    select (word, original, kept);
        int count = 0;
        foreach (var (word, original, kept) in cases)
        {
            string Sentence(int mask) => string.Join(" ", new[] { "call", "write", "sign" }
                .Select((verb, i) => (mask & (1 << i)) == 0 ? $"We will {verb}." : $"We will {word} {verb}."));
            await ReplayAsync(Sentence(original), Sentence(kept), violations, TestContext.Current.CancellationToken);
            count++;
        }
        Assert.Equal(54, count);
        Assert.True(violations.Count == 0, $"{violations.Count} of 54. " + string.Join(" | ", violations.Take(2)));
    }

    private static async Task ReplayAsync(string raw, string answer, List<string> violations, CancellationToken token)
    {
        var policy = new FakePolicySource();
        policy.Current = policy.Current with { CleanupPass = true };
        var clock = new FakeTimeProvider();
        using var handler = new RecordingHandler();
        using var http = new HttpClient(handler);
        var dictionary = new FakeDictionary();
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "fixture", clock), dictionary, policy, clock);
        var service = new EngineTranscriptionService(new FakeEngine().Answer(raw), new FakeEncoder(),
            cleanup, policy, dictionary, () => true, clock);
        Reply(handler, answer);
        using var h = new CoordinatorHarness(transcriptionOverride: service, currentProvider: () => TranscriptionProvider.OpenAI);
        var db = new HistoryStore(new FileLayout(h.Sandbox), time: h.Time);
        h.Coordinator.SessionUpdated += (_, e) => db.IndexIfPresent(e.Meta, e.Folder);
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        var folder = h.Coordinator.ActiveSessionFolder!;
        await File.WriteAllBytesAsync(FileLayout.AudioPcm(folder), new byte[32_000], token);
        h.Handle(HotkeyIntent.Finalize);
        for (int i = 0; i < 100_000 && !h.State.IsTerminal; i++)
        {
            token.ThrowIfCancellationRequested();
            h.Pump();
            await Task.Yield();
        }
        Assert.Equal(new DictationState.Done(DictationOutcome.Inserted), h.State);
        Assert.Single(handler.Requests);
        db.Reindex();
        var row = Assert.Single(db.Records());
        Assert.Equal(raw, row.RawTranscript);
        Assert.Equal(row.CleanedTranscript, h.Inserter.InsertedText);
        var verdict = ValidationGate.Validate(raw, answer);
        Assert.Equal(verdict.Accepted ? answer : raw, h.Inserter.InsertedText);
        var expectedModel = raw == answer ? $"fake-model+{policy.Current.Gemini.CleanupModel}" : "fake-model";
        Assert.Equal(expectedModel, SessionMetaFile.TryRead(folder)?.ModelId);
        if (raw == answer)
        {
            Assert.True(verdict.Accepted);
        }
        else if (verdict.Accepted)
        {
            violations.Add($"{raw} → {h.Inserter.InsertedText}");
        }
    }

    [Fact]
    public async Task Changed_amounts_and_clauses_count_as_trips_and_keep_dictionary_rules()
    {
        var clock = new FakeTimeProvider();
        using var temp = new TempLayout();
        using var settings = new SettingsStore(temp.Layout, clock);
        settings.SetSmartCleanupPass(true);
        var dictionary = new FakeDictionary();
        dictionary.Rules.Add(new ReplacementRule("helo", "hello"));
        using var handler = new RecordingHandler();
        using var http = new HttpClient(handler);
        var policy = (ITranscriptionPolicySource)settings;
        var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "fixture", clock), dictionary, policy, clock);
        (string Raw, string Answer, string Expected)[] changed =
        [
            ("helo, send $17.", "helo, send $71.", "hello, send $17."),
            ("helo, do not call. Do not write.", "helo, do not call. Do write.", "hello, do not call. Do not write."),
            ("helo, send $17.", "helo, send €17.", "hello, send $17."),
        ];
        for (int i = 0; i < changed.Length; i++)
        {
            clock.Advance(TimeSpan.FromHours(1));
            Reply(handler, changed[i].Answer);
            var (text, applied) = await cleanup.TryCleanupAsync(changed[i].Raw, DictationContext.Empty,
                policy.Current.Gemini, TestContext.Current.CancellationToken);
            Assert.False(applied);
            Assert.Equal(changed[i].Expected, text);
            Assert.Equal(i + 1, settings.Current.GateTrips.Count);
            Assert.Equal(i < 2, settings.Current.SmartCleanupPass);
        }
    }

    [Fact]
    public async Task Three_rejections_inside_the_open_day_disable_cleanup_until_reenabled()
    {
        var token = TestContext.Current.CancellationToken;
        var day = TimeSpan.FromDays(1);
        TimeSpan[] delays = [TimeSpan.Zero, TimeSpan.FromHours(1), TimeSpan.FromHours(12),
            day - TimeSpan.FromTicks(1), day, day + TimeSpan.FromTicks(1)];
        var schedules = from first in delays from second in delays select (first, second);
        foreach (var (first, second) in schedules)
        {
            using var temp = new TempLayout();
            var clock = new FakeTimeProvider();
            var dictionary = new FakeDictionary();
            dictionary.Rules.Add(new ReplacementRule("helo", "hello"));
            using var handler = new RecordingHandler();
            using var http = new HttpClient(handler);
            using (var settings = new SettingsStore(temp.Layout, clock))
            {
                settings.SetSmartCleanupPass(true);
                var policy = (ITranscriptionPolicySource)settings;
                var cleanup = new GeminiCleanupPass(new GeminiClient(http, () => "fixture", clock), dictionary, policy, clock);
                foreach (var delay in new[] { TimeSpan.Zero, first, second })
                {
                    clock.Advance(delay);
                    Reply(handler, "Sure! Here is my response.");
                    var result = await cleanup.CleanupOrFallbackAsync("helo world", DictationContext.Empty,
                        policy.Current.Gemini, token);
                    Assert.Equal("hello world", result);
                }
                Assert.Equal(3, handler.Requests.Count);
            }
            using var reopened = new SettingsStore(temp.Layout, clock);
            Assert.Equal(first + second >= day, reopened.Current.SmartCleanupPass);
            Assert.Equal(1 + (second < day ? 1 : 0) + (first + second < day ? 1 : 0), reopened.Current.GateTrips.Count);
            reopened.SetSmartCleanupPass(true);
            Assert.Empty(reopened.Current.GateTrips);
            Assert.True(reopened.Current.SmartCleanupPass);
        }
    }
}
