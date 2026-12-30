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

global using WhisperJot.Core.Learning;
using WhisperJot.Core.History;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.App.Pages;

internal sealed class FixObserver
{
    internal int Calls { get; private set; }
    internal bool UndoSaved { get; set; }
    internal LearnedWords Undo(LearnedWords learned) => learned with { Saved = UndoSaved };

    internal LearnedWords? LearnFromFix(string original, string fixedText)
    {
        Calls++;
        var entry = new DictionaryEntry(Guid.NewGuid(), fixedText, original, false, DateTimeOffset.UnixEpoch, DictionarySource.Auto);
        return new LearnedWords([entry], new HashSet<Guid>(), new HashSet<Guid>());
    }
}

internal sealed partial class Editor(HistoryStore history, bool accept)
{
    internal enum InfoBarSeverity { Success, Informational, Error }
    private readonly (HistoryStore History, FixObserver Learning) _services = (history, new FixObserver());
    internal Func<Task>? BeforeSave { get; init; }
    internal Action? AfterRefusal { get; init; }
    internal int Learned => _services.Learning.Calls;
    internal string? OfferedUndo { get; private set; }
    private void ShowLearned(LearnedWords learned) => OfferedUndo = learned.Headline;
    internal int Confirmations { get; private set; }
    internal InfoBarSeverity? Result { get; private set; }
    private void Say(string text, InfoBarSeverity value) => Result = value;

    private LearnedWords? _shownLearned = new([], new HashSet<Guid>(), new HashSet<Guid>());
    private Editor LearnedBar => this;
    private bool IsOpen { get; set; } = true;
    internal bool Undo(bool saved)
    {
        _services.Learning.UndoSaved = saved;
        OnUndoLearned(this, new object());
        return IsOpen && _shownLearned is not null;
    }

    // WinUI PrimaryButtonClick deferrals, Microsoft Learn 2026-12-30.
    private sealed class Click
    {
        internal bool Cancel { get; set; }
        internal bool Completed { get; private set; }
        internal Click GetDeferral() => this;
        internal void Complete() => Completed = true;
    }

    private sealed class Field
    {
        public string Text { get; set; } = "";
        public bool IsReadOnly { get; set; }
    }
    private Field Draft { get; } = new();
    private Field Hint { get; } = new();
    private string PrimaryButtonText { get; set; } = "Save";
    private string CloseButtonText { get; set; } = "Cancel";
    private event Func<Editor, Click, Task>? PrimaryButtonClick;

    private async Task ShowAsync()
    {
        var draft = Draft.Text;
        for (int attempt = 0; attempt < 3; attempt++)
        {
            var click = new Click();
            await PrimaryButtonClick!(this, click);
            Assert.True(click.Completed);
            Assert.False(Draft.IsReadOnly);
            if (!click.Cancel) { return; }
            Assert.Equal(draft, Draft.Text);
            if (Hint.Text.Contains("changed", StringComparison.Ordinal))
            {
                Assert.Equal("Save mine", PrimaryButtonText);
                Assert.Equal("Keep the new text", CloseButtonText);
                Confirmations++;
                Result = InfoBarSeverity.Informational;
                if (!accept) { return; }
            }
            else
            {
                Assert.Contains("Couldn't save", Hint.Text, StringComparison.Ordinal);
                Result = InfoBarSeverity.Error;
                if (AfterRefusal is null) { return; }
                AfterRefusal();
            }
        }
        Assert.Fail("Unexpected repeated confirmation or refusal");
    }

    private bool _started;
    private async Task<T> SaveAsync<T>(Func<T> work)
    {
        Assert.True(Draft.IsReadOnly);
        if (!_started && BeforeSave is not null)
        {
            await BeforeSave();
        }
        _started = true;
        return await Task.Run(work);
    }
}

public sealed class EditOrderTests : RetryFixture
{
    [Fact]
    public void Refused_undo_shows_an_error_and_keeps_the_action_available()
    {
        var editor = new Editor(Store, false);
        Assert.True(editor.Undo(false));
        Assert.Equal(Editor.InfoBarSeverity.Error, editor.Result);
        Assert.False(editor.Undo(true));
        Assert.Equal(Editor.InfoBarSeverity.Informational, editor.Result);
    }

    [Fact]
    public async Task Refused_save_keeps_the_draft_for_another_attempt()
    {
        var folder = MakeRow(SessionStatus.Inserted, transcript: "old");
        var row = new HistoryRow(Record(folder), "", Clock.GetUtcNow(), TranscriptionSelection.Capture(new SettingsSnapshot()));
        var refusal = Directory.CreateDirectory(FileLayout.MetaJson(folder) + ".tmp");
        var editor = new Editor(Store, false)
        {
            AfterRefusal = () =>
            {
                Assert.Equal("old", Record(folder).DisplayText);
                refusal.Delete();
            },
        };
        await editor.FixAsync(row, " my fix ");
        Assert.False(refusal.Exists);
        Assert.Equal(Editor.InfoBarSeverity.Success, editor.Result);
        Assert.Equal(1, editor.Learned);
        Assert.Equal("my fix", editor.OfferedUndo);
        Store.Reindex();
        Assert.Equal("my fix", Assert.Single(Store.Records()).DisplayText);
    }

    [Theory]
    [InlineData("before", false)]
    [InlineData("before", true)]
    [InlineData("between", false)]
    [InlineData("between", true)]
    [InlineData("deleted", false)]
    [InlineData("unchanged", true)]
    public async Task Replacing_a_new_retry_requires_confirmation(string timing, bool accept)
    {
        var token = TestContext.Current.CancellationToken;
        var folder = MakeRow(SessionStatus.Inserted, transcript: "old");
        var row = new HistoryRow(Record(folder), "", Clock.GetUtcNow(), TranscriptionSelection.Capture(new SettingsSnapshot { TranscriptionProvider = Chosen }));
        Stub.Answer(folder, () => new("decoded", "replacement", "test"));
        using var queue = MakeQueue();

        async Task RetryAsync() => Assert.Equal(RetryOutcome.Recovered, await queue.RetrySingleAsync(row.Record, token));

        if (timing == "before")
        {
            await RetryAsync();
        }
        var editor = new Editor(Store, accept)
        {
            BeforeSave = async () =>
            {
                if (timing == "between")
                {
                    await RetryAsync();
                }
                if (timing == "deleted")
                {
                    Assert.Equal(HistoryDeletion.Deleted, Store.Delete(row.Id, true));
                }
            },
        };
        await editor.FixAsync(row, " fix ");
        Store.Reindex();
        var current = Store.Find(row.Id);
        if (timing == "deleted")
        {
            Assert.Null(current);
            Assert.Equal(Editor.InfoBarSeverity.Error, editor.Result);
            Assert.Equal(0, editor.Learned);
            Assert.Null(editor.OfferedUndo);
            return;
        }
        Assert.NotNull(current);
        bool conflict = timing is "before" or "between";
        bool save = !conflict || accept;
        Assert.True(editor.Confirmations == (conflict ? 1 : 0) && current.DisplayText == (save ? "fix" : "replacement"),
            $"retry={timing} accept={accept} confirmations={editor.Confirmations} text={current.DisplayText} learned={editor.Learned}");
        Assert.Equal(conflict ? "decoded" : "old", current.RawTranscript);
        Assert.Equal(save ? 1 : 0, editor.Learned);
        Assert.Equal(save ? "fix" : null, editor.OfferedUndo);
        Assert.Equal(save ? Editor.InfoBarSeverity.Success : Editor.InfoBarSeverity.Informational, editor.Result);
    }
}
