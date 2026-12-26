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

using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.History;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Tests.Insertion;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests;

public sealed class DestinationVerificationTests : RetryFixture
{
    [Fact]
    public async Task Every_automatic_request_uses_an_authorized_destination()
    {
        var token = TestContext.Current.CancellationToken;
        var providers = Enum.GetValues<TranscriptionProvider>();
        var ids = providers.Select(p => p.StableId()).ToArray();
        Assert.Distinct(ids);
        string?[] origins = [.. ids, null, "unknown"];
        var requests = new List<TranscriptionProvider>();
        ITranscriptionService Endpoint(TranscriptionProvider provider)
        {
            var service = new ScriptedTranscription();
            service.AnswerAll(() =>
            {
                requests.Add(provider);
                return new TranscriptionResult("words", "Words.", provider.StableId());
            });
            return service;
        }
        var router = new RoutingTranscriptionService(Endpoint(TranscriptionProvider.Gemini),
            providers.Where(p => p != TranscriptionProvider.Gemini).ToDictionary(p => p, Endpoint));
        using var queue = new RetryQueue(Store, router, Network, () => 7, () => Chosen, Clock);
        var scanner = new RecoveryScanner(Store, router, () => 7, () => Chosen);
        foreach (var selected in providers)
        {
            Chosen = selected;
            foreach (var origin in origins)
            {
                foreach (var status in new[] { SessionStatus.QueuedForRetry, SessionStatus.Transcribing })
                {
                    var folder = MakeRow(status);
                    var saved = Meta(folder) with { Provider = origin };
                    SessionMetaFile.Write(saved, folder);
                    Store.Upsert(saved, folder);
                    requests.Clear();
                    if (status == SessionStatus.Transcribing)
                    {
                        await scanner.ScanAndRecoverAsync(token);
                    }
                    else
                    {
                        await queue.DrainAsync(cancellationToken: token);
                    }
                    var allowed = origin is null || origin == selected.StableId();
                    Assert.True(allowed ? requests.Count == 1 && requests[0] == selected : requests.Count == 0,
                        $"{status} for {origin ?? "legacy"} → {selected}, got [{string.Join(", ", requests)}]");
                    Assert.Equal(allowed ? SessionStatus.Recovered : SessionStatus.QueuedForRetry, Meta(folder).Status);
                    Assert.Equal(origin, Meta(folder).Provider);
                    Assert.Equal(HistoryDeletion.Deleted, Store.Delete(Record(folder).Id, removeFolder: true));
                }
            }
        }
    }
}

public sealed class VerificationTests
{
    [Fact]
    public void Dictionary_substitutes_each_original_token_once()
    {
        string[] tokens = ["a", "b", "aa", "a_b"];
        ReplacementRule[] choices = [new("a", "a"), new("a", "b"), new("b", "a"), new("b", "b")];
        foreach (var first in choices)
        {
            foreach (var second in choices)
            {
                ReplacementRule[] rules = [first, second];
                for (var code = 0; code < 256; code++)
                {
                    var words = Enumerable.Range(0, 4).Select(i => tokens[(code >> (2 * i)) & 3]).ToArray();
                    var input = string.Join(' ', words);
                    var expected = string.Join(' ', words.Select(w => rules.FirstOrDefault(r => r.Wrong == w)?.Right ?? w));
                    Assert.Equal(expected, ReplacementEngine.Apply(rules, input));
                }
            }
        }
    }

    [Fact]
    public void Typing_batches_preserve_text_and_never_split_newlines_or_surrogate_pairs()
    {
        string[] alphabet = ["a", "\r", "\n", "😀"];
        for (var code = 0; code < 1024; code++)
        {
            var text = string.Concat(Enumerable.Range(0, 5).Select(i => alphabet[(code >> (2 * i)) & 3]));
            for (var size = 1; size <= 10; size++)
            {
                var cursor = 0;
                foreach (var range in TypingChunks.Split(text, size))
                {
                    var (start, length) = range.GetOffsetAndLength(text.Length);
                    Assert.Equal(cursor, start);
                    Assert.InRange(length, 1, size + 1);
                    cursor += length;
                    if (cursor < text.Length)
                    {
                        Assert.False(char.IsSurrogatePair(text, cursor - 1));
                        Assert.False(text[cursor - 1] == '\r' && text[cursor] == '\n');
                    }
                }
                Assert.Equal(text.Length, cursor);
            }
        }
    }

    // One foreground change per inspection, then a stable foreground. A new
    // process must get its own verdict before it receives synthetic input.
    // xUnit v3 explicit tests and Microsoft FakeTimeProvider, checked 2026-12-26.
    [Fact(Explicit = true)]
    public async Task Only_the_inspected_process_receives_input()
    {
        var token = TestContext.Current.CancellationToken;
        var violations = new List<string>();
        for (var changes = 0; changes <= 4; changes++)
        {
            foreach (var verdict in new[] { FocusVerdict.InTarget, FocusVerdict.SecureField, FocusVerdict.Unknown })
            {
                foreach (var text in new[] { "words", "two\nlines" })
                {
                    var keyboard = new FakeKeyboard();
                    var clipboard = new FakeClipboard();
                    var front = new FakeForeground();
                    var focus = new FakeFocus(verdict);
                    for (var i = 0; i < changes; i++)
                    {
                        focus.Sequence.Enqueue(FocusVerdict.InTarget);
                    }
                    focus.DuringInspection = () =>
                    {
                        if (focus.Inspected.Count <= changes)
                        {
                            front.ProcessId++;
                        }
                    };
                    var time = new FakeTimeProvider();
                    using var paster = new ClipboardPaster(clipboard, keyboard, time);
                    var ladder = new InsertionCoordinator(paster, keyboard, focus, front, new FakeKeyboardState(), time: time);
                    var outcome = await ladder.InsertAsync(text, front.Current, token);
                    var inspected = focus.Inspected.Last().TargetProcessId;
                    var sent = keyboard.Typed is not null || keyboard.Pastes > 0;
                    if (sent && (inspected != front.ProcessId || verdict != FocusVerdict.InTarget))
                    {
                        violations.Add($"{changes} switches, last checked {inspected}, foreground {front.ProcessId} " +
                            $"(scripted verdict {verdict}), {(keyboard.Pastes > 0 ? "paste" : "typing")}");
                    }
                    if (inspected == front.ProcessId && verdict == FocusVerdict.SecureField)
                    {
                        Assert.Equal(InsertionOutcome.BlockedSecureField, outcome);
                        Assert.Equal(1u, clipboard.SequenceNumber);
                    }
                    if (changes == 0 && verdict == FocusVerdict.InTarget)
                    {
                        Assert.True(sent);
                    }
                }
            }
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }
}
