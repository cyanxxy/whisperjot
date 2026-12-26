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

using WhisperJot.Core.History;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.App.Pages;

internal sealed class LearnedWords;

internal sealed class FixObserver
{
    internal int Calls { get; private set; }

    internal LearnedWords? LearnFromFix(string original, string fixedText)
    {
        Calls++;
        return null;
    }
}

internal sealed partial class Editor(HistoryStore history, bool accept)
{
    internal enum InfoBarSeverity { Success, Informational, Error }
    private readonly (HistoryStore History, FixObserver Learning) _services = (history, new FixObserver());
    private object XamlRoot { get; } = new();
    private Editor Dialogs => this;
    internal Func<Task>? BeforeSave { get; init; }
    internal int Learned => _services.Learning.Calls;
    internal int Confirmations { get; private set; }
    internal InfoBarSeverity? Result { get; private set; }
    private void Say(string text, InfoBarSeverity value) => Result = value;

    private Task<bool> ConfirmAsync(object root, string title, string body, string yes, string no)
    {
        Confirmations++;
        return Task.FromResult(accept);
    }

    // Task.Run(Func<TResult>), .NET 10 reference, reviewed 2026-12-26.
    // Delay the second worker before it reads the row under CorrectionLock.
    private async Task<T> SaveAsync<T>(Func<T> work)
    {
        if (BeforeSave is not null)
        {
            await BeforeSave();
        }
        return await Task.Run(work);
    }
}

public sealed class EditOrderTests : RetryFixture
{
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
        var row = new HistoryRow(Record(folder), "", Clock.GetUtcNow(), Chosen);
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
            return;
        }
        Assert.NotNull(current);
        bool conflict = timing is "before" or "between";
        bool save = !conflict || accept;
        Assert.True(editor.Confirmations == (conflict ? 1 : 0) && current.DisplayText == (save ? "fix" : "replacement"),
            $"retry={timing} accept={accept} confirmations={editor.Confirmations} text={current.DisplayText} learned={editor.Learned}");
        Assert.Equal(conflict ? "decoded" : "old", current.RawTranscript);
        Assert.Equal(save ? 1 : 0, editor.Learned);
        Assert.Equal(save ? Editor.InfoBarSeverity.Success : Editor.InfoBarSeverity.Informational, editor.Result);
    }
}
