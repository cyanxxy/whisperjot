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

using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using WhisperJot.Core.History;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Tests.History;

namespace Microsoft.UI.Xaml
{
    public enum Visibility { Visible, Collapsed }
    public class FrameworkElement { public string? Tag { get; set; } }
    internal sealed class Application
    {
        public static Application Current { get; } = new();
        public Dictionary<string, object> Resources { get; } = new() { ["JotInactiveIconOpacity"] = 0.5 };
    }
}

namespace WhisperJot.App.Pages
{
    internal sealed partial class HistoryPage(HistoryStore history, SettingsStore settings, DateTimeOffset now)
    {
        private sealed record Services(HistoryStore History, SettingsStore Settings)
        {
            public TranscriptionSelection CaptureSelection() =>
                TranscriptionSelection.Capture(Settings.Current, currentSettings: () => Settings.Current);
        }
        private readonly Services _services = new(history, settings);
        private ObservableCollection<HistoryRow> _rows = [];
        private int _refreshGeneration;
        private string _shownQuery = "";
        private bool _closed;
        private DateTimeOffset Now { get; } = now;
        private sealed class Surface
        {
            public string Text { get; set; } = "";
            public object? ItemsSource { get; set; }
        }
        private Surface SearchBox { get; } = new();
        private Surface Rows { get; } = new();
        public HistoryStats? LastStats { get; private set; }
        private void ShowStats(HistoryStats stats) => LastStats = stats;
        public IReadOnlyList<HistoryRow> Shown => _rows;
        public HistoryRow? Lookup(string id) => RowFor(new FrameworkElement { Tag = id });
        public void Close() => _closed = true;

        // Snapshot synchronously, then control completion independently.
        // TaskCompletionSource, Microsoft .NET 10 reference, checked 2026-12-26.
        private readonly List<TaskCompletionSource> _gates = [];
        private readonly List<Task> _tasks = [];
        private async Task<(List<HistoryRow>, HistoryStats)> Suspend(List<HistoryRow> rows, HistoryStats stats)
        {
            var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            _gates.Add(gate);
            await gate.Task;
            return (rows, stats);
        }
        public void Request(string query)
        {
            SearchBox.Text = query;
            _tasks.Add(Refresh());
        }
        public async Task CompleteAsync(int index, CancellationToken token)
        {
            _gates[index].SetResult();
            await _tasks[index].WaitAsync(token);
        }
    }

    internal sealed partial class DictionaryPage(DictionaryStore dictionary)
    {
        private readonly DictionaryStore _dictionary = dictionary;
        private readonly ObservableCollection<DictionaryRow> _rows = [];
        public DictionaryRow? Lookup(string id) => RowFor(new FrameworkElement { Tag = id });
        public IReadOnlyList<DictionaryRow> Update()
        {
            Refresh();
            return _rows;
        }
    }

    public sealed class HistoryActionTests : RetryFixture
    {
        private TranscriptionSelection Selection => TranscriptionSelection.Capture(new SettingsSnapshot { TranscriptionProvider = Chosen });

        [Fact]
        public async Task Retry_button_requires_audio_after_retention()
        {
            var token = TestContext.Current.CancellationToken;
            var violations = new List<string>();
            using var retry = MakeQueue();
            var policy = new RetentionPolicy(Layout, Clock);
            var statuses = new[] { SessionStatus.Inserted, SessionStatus.CopiedToClipboard,
                SessionStatus.AwaitingChip, SessionStatus.HeldSecure, SessionStatus.Recovered };
            foreach (var status in statuses)
            foreach (var (days, age) in new[] { (-1, 60), (0, 172800), (1, 86399), (1, 86400), (1, 86401) })
            {
                var folder = MakeRow(status, transcript: "old", ageSeconds: age);
                policy.PurgeExpiredAudio(days);
                bool audio = File.Exists(FileLayout.AudioPcm(folder));
                Assert.Equal(days == 0 || (days == 1 && age <= 86400), audio);
                Store.Reindex();
                var row = new HistoryRow(Assert.Single(Store.Records()), "", Clock.GetUtcNow(), Selection);
                int calls = Stub.CallCount;
                var outcome = await retry.RetrySingleAsync(row.Record, token);
                Assert.Equal(audio ? 1 : 0, Stub.CallCount - calls);
                Assert.Equal(audio ? RetryOutcome.Recovered : RetryOutcome.AudioGoneKeptText, outcome);
                Assert.Equal(audio ? "hello" : "old", Meta(folder).RawTranscript);
                if (row.CanRetry != audio) { violations.Add($"{status} days={days} age={age} outcome={outcome}"); }
                Assert.Equal(HistoryDeletion.Deleted, Store.Delete(row.Id, true));
            }
            var empty = MakeRow(SessionStatus.Failed, audio: false);
            var missing = new HistoryRow(Record(empty), "", Clock.GetUtcNow(), Selection);
            Assert.False(missing.CanRetry);
            Assert.Equal(RetryOutcome.AudioGone, await retry.RetrySingleAsync(missing.Record, token));
            Assert.True(violations.Count == 0, $"{violations.Count} of 26 cases. " + string.Join(" | ", violations.Take(2)));
        }

        [Theory]
        [InlineData(0)]
        [InlineData(1)]
        public void Incomplete_audio_never_enables_retry_or_promises_upload(int length)
        {
            var folder = MakeRow(SessionStatus.QueuedForRetry, code: "offline");
            File.WriteAllBytes(FileLayout.AudioPcm(folder), new byte[length]);
            var row = new HistoryRow(Record(folder), "", Clock.GetUtcNow(), Selection);
            Assert.False(row.CanRetry);
            Assert.DoesNotContain("automatically", row.Status, StringComparison.Ordinal);
        }

        [Fact]
        public async Task Automatic_claims_match_all_four_drain_triggers()
        {
            var token = TestContext.Current.CancellationToken;
            var violations = new HashSet<string>();
            using var retry = MakeQueue();
            foreach (string code in new[] { "recovered", "offline" })
            foreach (string? service in new string?[] { null, "gemini", "openAI", "future" })
            foreach (var signal in Enum.GetValues<DrainTrigger>())
            {
                string folder = MakeRow(SessionStatus.QueuedForRetry, code: code);
                SessionMetaFile.Write(Meta(folder) with { Provider = service }, folder);
                var row = new HistoryRow(Assert.Single(Store.Records()), "", Clock.GetUtcNow(), Selection);
                bool allowed = code != "recovered" && (service is null or "gemini");
                int calls = Stub.CallCount;
                await retry.DrainAsync(signal, token);
                Assert.Equal(allowed ? 1 : 0, Stub.CallCount - calls);
                Assert.Equal(allowed ? SessionStatus.Recovered : SessionStatus.QueuedForRetry, Meta(folder).Status);
                if (row.Status.Contains("retries automatically", StringComparison.Ordinal) != allowed)
                {
                    violations.Add($"{code}, {service}, automatic={allowed}, status={row.Status}");
                }
                if (!allowed)
                {
                    Assert.True(row.CanRetry);
                    Assert.Equal(service, Meta(folder).Provider);
                    Assert.Equal(RetryOutcome.Recovered, await retry.RetrySingleAsync(row.Record, token));
                    Assert.Equal(calls + 1, Stub.CallCount);
                    Assert.Equal("gemini", Meta(folder).Provider);
                }
                Assert.Equal(HistoryDeletion.Deleted, Store.Delete(row.Id, true));
            }
            Assert.True(violations.Count == 0, string.Join(" | ", violations));
        }

        [Fact]
        public async Task Newest_read_wins_and_closed_pages_ignore_late_completions()
        {
            var token = TestContext.Current.CancellationToken;
            using var settings = new SettingsStore(Layout, Clock);
            foreach (var sequence in new[] { "012", "021", "102", "120", "201", "210" })
            foreach (bool filter in new[] { false, true })
            for (int close = 0; close <= 3; close++)
            {
                var page = new HistoryPage(Store, settings, Clock.GetLocalNow());
                for (int i = 0; i < 3; i++)
                {
                    MakeRow(SessionStatus.Inserted, transcript: $"item{i}", ageSeconds: 30 - i);
                    page.Request(filter ? $" item{i} " : "");
                }
                bool painted = false;
                for (int step = 0; step < 3; step++)
                {
                    if (step == close) { page.Close(); }
                    int i = sequence[step] - '0';
                    await page.CompleteAsync(i, token);
                    painted |= i == 2 && step < close;
                    Assert.Equal(painted ? (filter ? 1 : 3) : 0, page.Shown.Count);
                    Assert.Equal(painted ? "item2" : null, page.Shown.FirstOrDefault()?.Text);
                    Assert.Equal(painted ? 3 : (int?)null, page.LastStats?.TotalDictations);
                }
                Assert.Equal(0, Store.DeleteAll(removeFolders: true));
            }
        }

        [Fact]
        public async Task History_actions_for_a_tag_follow_reordering_edits_and_removal()
        {
            var token = TestContext.Current.CancellationToken;
            using var settings = new SettingsStore(Layout, Clock);
            var page = new HistoryPage(Store, settings, Clock.GetLocalNow());
            var folder = MakeRow(SessionStatus.QueuedForRetry, code: "offline", madeFor: TranscriptionProvider.OpenAI);
            page.Request("");
            await page.CompleteAsync(0, token);
            var first = Assert.Single(page.Shown);
            Assert.Contains("OpenAI", first.Status, StringComparison.Ordinal);
            Assert.False(first.HasText);
            settings.Update(s => s with { TranscriptionProvider = TranscriptionProvider.OpenAI });
            MakeRow(SessionStatus.Inserted, transcript: "newer", ageSeconds: 5);
            page.Request("");
            await page.CompleteAsync(1, token);
            var moved = page.Lookup(first.Id)!;
            Assert.Same(page.Shown[1], moved);
            Assert.NotSame(first, moved);
            Assert.Contains("automatically", moved.Status, StringComparison.Ordinal);
            Assert.Equal("", moved.Day);
            var edit = Meta(folder) with { RawTranscript = "old", CleanedTranscript = "fixed", Status = SessionStatus.Recovered };
            Store.Persist(edit, folder);
            page.Request("");
            await page.CompleteAsync(2, token);
            Assert.Equal("fixed", page.Lookup(first.Id)?.Text);
            Assert.Equal(HistoryDeletion.Deleted, Store.Delete(first.Id, true));
            page.Request("");
            await page.CompleteAsync(3, token);
            Assert.Null(page.Lookup(first.Id));
            Assert.Equal("newer", Assert.Single(page.Shown).Text);
        }

        [Fact]
        public void Dictionary_actions_follow_identity_after_star_edit_and_delete()
        {
            using var dictionary = new DictionaryStore(Layout, Clock);
            var page = new DictionaryPage(dictionary);
            Assert.True(dictionary.Add("Kubernetes"));
            Assert.True(dictionary.Add("Swift"));
            var initial = page.Update();
            var last = initial[^1];
            var other = initial[0];
            dictionary.ToggleStar(last.Entry.Id);
            Assert.Equal(last.Id, page.Update()[0].Id);
            Assert.True(page.Lookup(last.Id)?.Entry.Starred);
            Assert.Same(other, page.Lookup(other.Id));
            Assert.True(dictionary.Update(last.Entry.Id, "Chromium", "chrome yum"));
            page.Update();
            Assert.Equal("Chromium", page.Lookup(last.Id)?.Term);
            Assert.Contains("chrome yum", page.Lookup(last.Id)?.Detail, StringComparison.Ordinal);
            dictionary.Remove(last.Entry.Id);
            Assert.Same(other, Assert.Single(page.Update()));
            Assert.Null(page.Lookup(last.Id));
        }
    }
}
