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
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.Core.Tests.Session;

public sealed class ScreenVerificationTests
{
    [Fact(Explicit = true)]
    public void Every_three_session_schedule()
    {
        var input = Environment.GetEnvironmentVariable("JOT_SCREEN_CASES");
        Assert.NotNull(input);
        var schedules = input.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        Assert.Equal(80, schedules.Distinct(StringComparer.Ordinal).Count());
        var mismatches = new List<string>();
        foreach (var events in schedules)
        {
            var gates = Enumerable.Range(0, 3).Select(_ => new TaskCompletionSource<IReadOnlyList<string>>()).ToArray();
            int calls = 0;
            using var h = new CoordinatorHarness(screenTerms: (_, _) => gates[calls++].Task);
            string[] expected = [];
            bool sent = false;
            foreach (char step in events)
            {
                switch (step)
                {
                    case 'A' or 'B' or 'C':
                        h.Capture = new FakeCapture(h.Time);
                        Assert.True(h.Handle(HotkeyIntent.Begin));
                        h.Pump();
                        Assert.True(h.Capture.Started);
                        Assert.Equal(step - 'A' + 1, calls);
                        break;
                    case '-' or '+':
                        h.Handle(HotkeyIntent.Cancel);
                        h.Pump();
                        Assert.IsType<DictationState.Cancelled>(h.State);
                        break;
                    case '!':
                        h.Handle(HotkeyIntent.Finalize);
                        h.Settle();
                        Assert.Equal(new DictationState.Done(DictationOutcome.Inserted), h.State);
                        sent = true;
                        break;
                    default:
                        int index = step - 'a';
                        string[] terms = [$"Window{index}"];
                        if (index == 2 && !sent)
                        {
                            expected = terms;
                        }
                        gates[index].SetResult(terms);
                        h.Pump();
                        break;
                }
            }
            Assert.Equal(1, h.Transcription.Calls);
            var seen = h.Transcription.SeenContext!.Terms;
            if (!expected.SequenceEqual(seen, StringComparer.Ordinal))
            {
                mismatches.Add($"{events} received {string.Join(',', seen)}");
            }
        }
        Assert.True(mismatches.Count == 0, $"{mismatches.Count} stale deliveries. {string.Join(" | ", mismatches.Take(3))}");
    }

    [Fact(Explicit = true)]
    public void Starred_terms_keep_their_slots_and_priority_at_the_byte_boundary()
    {
        using var root = new TempLayout();
        using var store = new DictionaryStore(root.Layout);
        var own = Enumerable.Range(0, 105).Select(i => "D" + i.ToString("D3", CultureInfo.InvariantCulture)).ToArray();
        var extra = Enumerable.Range(0, 30).Select(i => "É" + i.ToString("D2", CultureInfo.InvariantCulture)).ToArray();
        foreach (int count in new[] { 0, 69, 70, 71, 99, 100, 105 })
        {
            foreach (int starred in new[] { 0, Math.Min(70, count), Math.Min(71, count), count }.Distinct())
            {
                store.Save(own.Take(count).Select((term, i) => new DictionaryEntry(
                    Guid.NewGuid(), term, null, i < starred, DateTimeOffset.UnixEpoch.AddSeconds(200 - i))).Reverse());
                foreach (int hints in new[] { 0, 1, 29, 30 })
                {
                    // Allocate slots by priority first, then emit Dictionary
                    // terms before the reserved hints. All costs are five.
                    var allowed = own.Take(starred).Concat(extra.Take(hints)).Concat(own.Take(count).Skip(starred)).Take(100);
                    var ordered = allowed.OrderBy(term => term[0] == 'É').ToArray();
                    foreach (int budget in new[] { 0, 4, 5, 349, 350, 351, 499, 500, 2048 })
                    {
                        Assert.Equal(ordered.Take(budget / 5), store.SanitizedVocabulary(extra.Take(hints), budget));
                    }
                }
            }
        }
    }
}
