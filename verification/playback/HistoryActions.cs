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

using Microsoft.UI.Xaml;
using WhisperJot.Core.History;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Transcription;

namespace WhisperJot.App.Pages;

internal sealed partial class HistoryPage
{
    internal sealed class Button : FrameworkElement
    {
        public bool IsEnabled { get; set; } = true;
    }

    private RetryQueue Queue { get; set; } = null!;
    private Surface EmptyLine { get; } = new();
    private HistoryPage DispatcherQueue => this;
    private readonly Queue<Action> _pageActions = new();
    private void TryEnqueue(Action callback) => _pageActions.Enqueue(callback);

    internal void ChangeProvider(TranscriptionProvider next)
    {
        var settings = _services.Settings;
        settings.Changed += OnSettingsChanged;
        settings.Update(s => s with { TranscriptionProvider = next });
        settings.Changed -= OnSettingsChanged;
        Assert.Single(_pageActions);
        _pageActions.Dequeue()();
    }

    internal Task RetryAsync(Button button, RetryQueue queue)
    {
        Queue = queue;
        return OnRetry(button, new object());
    }

    internal void Delete(string id) => OnDelete(new Button { Tag = id }, new object());
}

public sealed class HistoryActionLifetimeTests : RetryFixture
{
    private sealed class Paused : ITranscriptionService
    {
        internal readonly TaskCompletionSource<TranscriptionResult> Reply = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal string? File { get; private set; }

        public Task<TranscriptionResult> TranscribeAsync(string pcmPath, TimeSpan duration,
            DictationContext context, CancellationToken cancellationToken)
        {
            File = pcmPath;
            return Reply.Task.WaitAsync(cancellationToken);
        }
    }

    [Fact]
    public async Task Retry_button_follows_its_current_row_after_recycling()
    {
        var token = TestContext.Current.CancellationToken;
        using var settings = new SettingsStore(Layout, Clock);
        foreach (bool canRetry in new[] { false, true })
        foreach (bool delete in new[] { false, true })
        foreach (bool success in new[] { false, true })
        {
            var service = new Paused();
            using var queue = new RetryQueue(Store, service, Network, () => 0, () => Chosen, Clock);
            var original = Record(MakeRow(SessionStatus.Inserted, transcript: "first"));
            var other = Record(MakeRow(SessionStatus.Failed, audio: canRetry));
            var page = new HistoryPage(Store, settings, Clock.GetLocalNow());
            page.Request("");
            await page.CompleteAsync(0, token);
            var button = new HistoryPage.Button { Tag = original.Id };
            var action = page.RetryAsync(button, queue);
            Assert.False(action.IsCompleted);
            Assert.False(button.IsEnabled);
            Assert.Equal(original.Folder, Path.GetDirectoryName(service.File));
            if (delete) { page.Delete(original.Id); }
            else { page.Request(""); }
            await page.CompleteAsync(1, token);
            button.Tag = other.Id;
            if (success) { service.Reply.SetResult(new("new", "replacement", "test")); }
            else { service.Reply.SetException(new WhisperJot.Core.Transcription.TranscriptionException(
                WhisperJot.Core.Transcription.TranscriptionErrorKind.Timeout)); }
            await action.WaitAsync(token);
            Assert.Equal(canRetry, button.IsEnabled);
            await page.CompleteAsync(2, token);
            Assert.Null(page.Lookup(other.Id)!.Record.RawTranscript);
            if (delete) { Assert.Null(Store.Find(original.Id)); }
            else { Assert.Equal(success ? "replacement" : "first", Store.Find(original.Id)!.DisplayText); }
            Assert.Equal(0, Store.DeleteAll(removeFolders: true));
        }
    }

    [Fact]
    public async Task A_completed_delete_cannot_copy_the_cached_transcript()
    {
        using var settings = new SettingsStore(Layout, Clock);
        var token = TestContext.Current.CancellationToken;
        var stale = new List<string>();
        // An older request O is already running. Delete D starts refresh
        // N, and C is the user selecting Copy while the row is still visible.
        foreach (string order in new[] { "DCON", "DCNO", "DOCN", "DONC", "DNCO", "DNOC",
                                          "ODCN", "ODNC", "OCDN", "CODN", "CDON", "CDNO" })
        {
            var row = Record(MakeRow(SessionStatus.Inserted, transcript: "temporary words"));
            var page = new HistoryPage(Store, settings, Clock.GetLocalNow());
            page.Request("");
            await page.CompleteAsync(0, token);
            page.Request("");
            bool deleted = false;
            foreach (char step in order)
            {
                switch (step)
                {
                    case 'D':
                        page.Delete(row.Id);
                        Assert.Null(Store.Find(row.Id));
                        Assert.False(Directory.Exists(row.Folder));
                        deleted = true;
                        break;
                    case 'O': await page.CompleteAsync(1, token); break;
                    case 'N': await page.CompleteAsync(2, token); break;
                    case 'C':
                        if (page.Lookup(row.Id) is null) { Assert.True(deleted); break; }
                        var copied = page.Copy(row.Id, true);
                        if (!deleted) { Assert.Equal(("temporary words", true, false), copied); }
                        else if (copied.Confirmed || copied.Value == "temporary words") { stale.Add(order); }
                        break;
                }
            }
            Assert.Empty(page.Shown);
        }
        Assert.True(stale.Count == 0, $"Copy after Delete {stale.Count}/12: " + string.Join(", ", stale));
    }

    [Fact]
    public async Task Cached_actions_never_back_out_an_edit_that_has_not_painted_yet()
    {
        var token = TestContext.Current.CancellationToken;
        using var settings = new SettingsStore(Layout, Clock);
        using var queue = MakeQueue();
        var row = Record(MakeRow(SessionStatus.Inserted, transcript: "old"));
        var page = new HistoryPage(Store, settings, Clock.GetLocalNow());
        page.Request("");
        await page.CompleteAsync(0, token);
        Assert.True(Store.UpdateTranscript(row, "saved edit"));
        Assert.Equal(("saved edit", true, false), page.Copy(row.Id, true));
        await page.RetryAsync(new HistoryPage.Button { Tag = row.Id }, queue);
        Assert.Equal(0, Stub.CallCount);
        page.Delete(row.Id);
        Assert.Equal("saved edit", Store.Find(row.Id)?.DisplayText);
        await page.CompleteAsync(2, token);
        await page.CompleteAsync(1, token);
        Assert.Equal("saved edit", Assert.Single(page.Shown).Text);
    }

    [Theory]
    [InlineData(TranscriptionProvider.Gemini)]
    [InlineData(TranscriptionProvider.Microsoft)]
    [InlineData(TranscriptionProvider.OpenRouter)]
    public async Task Retry_waits_for_a_new_destination_on_the_same_service(TranscriptionProvider provider)
    {
        var token = TestContext.Current.CancellationToken;
        using var settings = new SettingsStore(Layout, Clock);
        settings.Update(s => s with { TranscriptionProvider = provider });
        TranscriptionSelection Current() => TranscriptionSelection.Capture(settings.Current, currentSettings: () => settings.Current);
        using var queue = new RetryQueue(Store, Stub, Network, () => 0, () => provider, Clock) { CurrentSelection = Current };
        var folder = MakeRow(SessionStatus.QueuedForRetry, code: "offline");
        Store.Persist(Meta(folder).Bind(Current()), folder);
        var page = new HistoryPage(Store, settings, Clock.GetLocalNow());
        page.Request("");
        await page.CompleteAsync(0, token);
        var row = Assert.Single(page.Shown);
        Assert.Contains("retries automatically", row.Status);
        settings.Update(s => s with
        {
            EndpointOverride = "https://gateway.example/test", MicrosoftResource = "other",
            ModelOverrides = new Dictionary<string, string>(StringComparer.Ordinal) { ["openRouter"] = "openai/gpt-transcribe" },
        });
        await page.RetryAsync(new HistoryPage.Button { Tag = row.Id }, queue);
        Assert.Equal(0, Stub.CallCount);
        await page.CompleteAsync(1, token);
        Assert.DoesNotContain("automatically", Assert.Single(page.Shown).Status);
        await page.RetryAsync(new HistoryPage.Button { Tag = row.Id }, queue);
        Assert.Equal(1, Stub.CallCount);
        Assert.True(Meta(folder).MayGoTo(Current()));
        await page.CompleteAsync(2, token);
    }

    [Fact]
    public async Task Retry_destination_matches_the_service_named_on_the_visible_row()
    {
        var token = TestContext.Current.CancellationToken;
        using var settings = new SettingsStore(Layout, Clock);
        var providers = Enum.GetValues<TranscriptionProvider>();
        var stale = new List<string>();
        int cases = 0, localToCloud = 0;
        var origin = TranscriptionProvider.OpenAI;
        foreach (var first in providers.Where(p => p != origin))
        foreach (var next in providers.Where(p => p != first))
        foreach (bool updated in new[] { false, true })
        {
            settings.Update(s => s with { TranscriptionProvider = first });
            var row = Record(MakeRow(SessionStatus.QueuedForRetry, code: "offline", madeFor: origin));
            var page = new HistoryPage(Store, settings, Clock.GetLocalNow());
            page.Request("");
            await page.CompleteAsync(0, token);
            page.ChangeProvider(next);
            // MainWindow reuses the History page. OnShown schedules a new
            // refresh. Its prior rows remain visible until ShowRows runs.
            page.OnShown();
            // Settings started read 1, then OnShown started read 2.
            await page.CompleteAsync(1, token);
            if (updated) { await page.CompleteAsync(2, token); }
            var shown = Assert.Single(page.Shown);
            Assert.True(shown.CanRetry);
            if (!updated) { Assert.Contains("Retry to use " + first.DisplayName(), shown.Status); }
            using var queue = new RetryQueue(Store, Stub, Network, () => 0, () => settings.Current.TranscriptionProvider, Clock);
            int before = Stub.CallCount;
            await page.RetryAsync(new HistoryPage.Button { Tag = row.Id }, queue);
            if (!updated)
            {
                // A stale local label must never send a recording to a cloud
                // service. Wait for the new label and explicitly click again.
                Assert.Equal(before, Stub.CallCount);
                await page.CompleteAsync(2, token);
                await page.CompleteAsync(3, token);
                shown = Assert.Single(page.Shown);
                Assert.True(shown.CanRetry);
                await page.RetryAsync(new HistoryPage.Button { Tag = row.Id }, queue);
            }
            Assert.Equal(before + 1, Stub.CallCount);
            Assert.True(Stub.SeenContext?.WasAskedForAgain);
            Assert.Equal(next, Stub.SeenContext?.Provider);
            if (shown.Status.Contains("Retry to use ", StringComparison.Ordinal)
                && !shown.Status.Contains("Retry to use " + next.DisplayName(), StringComparison.Ordinal))
            {
                stale.Add($"{first}->{next}, refreshed={updated}");
                if (first.RunsOnThisPc() && !next.RunsOnThisPc()) { localToCloud++; }
            }
            await page.CompleteAsync(updated ? 3 : 4, token);
            Assert.Equal("Hello.", Assert.Single(page.Shown).Text);
            Assert.Equal(HistoryDeletion.Deleted, Store.Delete(row.Id, true));
            cases++;
        }
        Assert.Equal(128, cases);
        Assert.True(stale.Count == 0,
            $"provider differs from Retry label {stale.Count}/{cases}, local label to cloud={localToCloud}: "
            + string.Join(" | ", stale.Take(3)));
    }
}
