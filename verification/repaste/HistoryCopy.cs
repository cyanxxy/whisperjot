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

using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;
using WhisperJot.Core.History;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.App.Pages;

// Clipboard.SetContent and DispatcherQueueTimer, Microsoft Learn,
// reviewed 2026-12-26. No WinRT access or real thread delays.
internal sealed partial class HistoryPage
{
    private enum InfoBarSeverity { Warning, Informational, Error, Success }
    private sealed class DataPackage
    {
        internal string? Value;
        internal void SetText(string text) => Value = text;
    }

    private sealed class Timer
    {
        internal bool Running;
        internal void Stop() => Running = false;
        internal void Start() => Running = true;
    }

    private readonly Timer _searchDebounce = new();
    private HistoryPage Clipboard => this;
    private HistoryPage IconFeedback => this;
    private bool _accept;
    private string? _contents;
    private bool _confirmed;
    private string? _warning;
    private void SetContent(DataPackage data)
    {
        if (!_accept) { throw new COMException("fixture"); }
        _contents = data.Value;
    }
    private void Say(string text, InfoBarSeverity severity) => _warning = severity == InfoBarSeverity.Warning ? text : null;
    private void Confirm(object sender) => _confirmed = true;
    public (string? Value, bool Confirmed, bool Warned) Copy(string id, bool accept)
    {
        _accept = accept;
        _contents = "original";
        _confirmed = false;
        _warning = null;
        OnCopy(new FrameworkElement { Tag = id }, new object());
        return (_contents, _confirmed, !string.IsNullOrEmpty(_warning));
    }
    public void Type(string text)
    {
        SearchBox.Text = text;
        OnSearchChanged(new object(), new object());
    }
    public void Tick()
    {
        Assert.True(_searchDebounce.Running);
        _searchDebounce.Stop();
        Request(SearchBox.Text);
    }
}

public sealed class HistoryCopyTests : RetryFixture
{
    [Fact]
    public async Task Copy_uses_the_shown_row_and_acknowledges_only_a_successful_write()
    {
        var token = TestContext.Current.CancellationToken;
        using var settings = new SettingsStore(Layout, Clock);
        var page = new HistoryPage(Store, settings, Clock.GetLocalNow());
        var absent = Record(MakeRow(SessionStatus.Failed));
        var target = Record(MakeRow(SessionStatus.Inserted, transcript: "raw"));
        page.Request("");
        await page.CompleteAsync(0, token);
        Assert.Equal(("original", false, false), page.Copy(absent.Id, true));
        Assert.Equal(("raw", true, false), page.Copy(target.Id, true));
        Assert.True(Store.UpdateTranscript(target, "fixed"));
        MakeRow(SessionStatus.Inserted, transcript: "newer", ageSeconds: 1);
        page.Request("");
        await page.CompleteAsync(1, token);
        Assert.Equal(("fixed", true, false), page.Copy(target.Id, true));
        Assert.Equal(("original", false, true), page.Copy(target.Id, false));
        Assert.Equal(HistoryDeletion.Deleted, Store.Delete(target.Id, true));
        page.Request("");
        await page.CompleteAsync(2, token);
        Assert.Equal(("original", false, false), page.Copy(target.Id, true));
    }

    [Fact]
    public async Task Pending_search_cannot_publish_after_a_newer_keystroke()
    {
        var token = TestContext.Current.CancellationToken;
        using var settings = new SettingsStore(Layout, Clock);
        foreach (var name in new[] { "alpha", "beta", "zeta" })
        {
            MakeRow(SessionStatus.Inserted, transcript: name);
        }
        var mismatches = new List<string>();
        foreach (string order in new[] { "RKTB", "KRTB", "KTRB", "KTBR" })
        foreach (string query in new[] { "beta", "", "  beta  ", "missing" })
        {
            var page = new HistoryPage(Store, settings, Clock.GetLocalNow());
            page.Request("zeta");
            await page.CompleteAsync(0, token);
            page.Type("alpha");
            page.Tick();
            bool changed = false;
            foreach (char step in order)
            {
                switch (step)
                {
                    case 'K':
                        page.Type(query);
                        changed = true;
                        break;
                    case 'T':
                        page.Tick();
                        break;
                    case 'B':
                        await page.CompleteAsync(2, token);
                        break;
                    case 'R':
                        var before = page.Shown.Select(r => r.Text).ToArray();
                        await page.CompleteAsync(1, token);
                        if (changed && !before.SequenceEqual(page.Shown.Select(r => r.Text)))
                        {
                            var row = Assert.Single(page.Shown);
                            mismatches.Add($"{order} query=[{query}] copied={page.Copy(row.Id, true).Value}");
                        }
                        break;
                }
            }
            Assert.Equal(Store.Records(query.Trim()).Select(r => r.Id).Order(), page.Shown.Select(r => r.Id).Order());
        }
        Assert.True(mismatches.Count == 0, $"stale searches {mismatches.Count}/16. {string.Join(" | ", mismatches)}");
    }
}
