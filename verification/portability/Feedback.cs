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

using System.Text;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.App.Pages;

internal enum InfoBarSeverity { Success, Error }

internal sealed class MemoryFile(byte[] bytes, bool fail = false)
{
    internal string Name => "fixture.csv";
    internal byte[] Bytes => fail ? throw new IOException("fixture read") : bytes;
    internal void Write(string text)
    {
        if (fail) { throw new IOException("fixture write"); }
        bytes = Encoding.UTF8.GetBytes(text);
    }
}

internal sealed class Picker(MemoryFile? file)
{
    internal Task<MemoryFile?> PickSingleFileAsync() => Task.FromResult(file);
    internal Task<MemoryFile?> PickSaveFileAsync() => Task.FromResult(file);
}

internal enum UnicodeEncoding { Utf8 }

internal static class FileIO
{
    internal static Task<byte[]> ReadBufferAsync(MemoryFile file) => Task.FromResult(file.Bytes);
    internal static Task WriteTextAsync(MemoryFile file, string text, UnicodeEncoding encoding)
    {
        Assert.Equal(UnicodeEncoding.Utf8, encoding);
        file.Write(text);
        return Task.CompletedTask;
    }
}

internal sealed partial class DictionaryPage
{
    internal (string Text, InfoBarSeverity Kind)? Feedback { get; private set; }
    private void Say(string text, InfoBarSeverity severity) => Feedback = (text, severity);
}

public sealed class DictionaryFileTests
{
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task Import_success_requires_the_word_to_survive_reopening(bool refuseWrite)
    {
        using var temp = new TempLayout();
        using var store = new DictionaryStore(temp.Layout);
        Assert.True(store.Add("Existing"));
        if (refuseWrite)
        {
            Directory.CreateDirectory(Path.Combine(temp.Layout.Root, "dictionary.json.tmp"));
        }
        var page = new DictionaryPage(store);
        await page.ImportAsync(new Picker(new MemoryFile("term,misspelling\nApollo,Atlas"u8.ToArray())));
        using var reopened = new DictionaryStore(temp.Layout);
        bool retained = reopened.Entries.Any(e => e.Term == "Apollo");
        Assert.NotNull(page.Feedback);
        Assert.True(retained == (page.Feedback.Value.Kind == InfoBarSeverity.Success),
            $"{page.Feedback.Value.Text} Saved={retained}");
        if (!refuseWrite)
        {
            Assert.True(retained);
            Assert.Equal("Imported 1 word.", page.Feedback.Value.Text);
        }
    }

    [Fact]
    public async Task Cancelling_either_picker_preserves_the_dictionary_and_shows_no_success()
    {
        using var temp = new TempLayout();
        using var store = new DictionaryStore(temp.Layout);
        Assert.True(store.Add("Existing"));
        var page = new DictionaryPage(store);
        await page.ImportAsync(new Picker(null));
        await page.ExportAsync(new Picker(null));
        Assert.Null(page.Feedback);
        Assert.Equal("Existing", Assert.Single(store.Entries).Term);
    }

    [Fact]
    public async Task Errors_in_either_picker_and_undecodable_input_report_failure()
    {
        using var temp = new TempLayout();
        using var store = new DictionaryStore(temp.Layout);
        foreach (var file in new MemoryFile[] { new([], true), new([65, 0, 66, 0]) })
        {
            var page = new DictionaryPage(store);
            await page.ImportAsync(new Picker(file));
            Assert.Equal(InfoBarSeverity.Error, page.Feedback?.Kind);
        }
        var output = new DictionaryPage(store);
        await output.ExportAsync(new Picker(new MemoryFile([], true)));
        Assert.Equal(InfoBarSeverity.Error, output.Feedback?.Kind);
        Assert.Empty(store.Entries);
    }

    [Fact]
    public async Task Second_import_accounts_for_remaining_words_and_export_uses_the_store()
    {
        using var temp = new TempLayout();
        using var store = new DictionaryStore(temp.Layout);
        var page = new DictionaryPage(store);
        var input = string.Join('\n', Enumerable.Range(0, 1003).Select(i => $"item{i}"));
        var picker = new Picker(new MemoryFile(Encoding.UTF8.GetBytes(input)));
        await page.ImportAsync(picker);
        Assert.Equal("Imported 1000 words. Import the file again for 3 more.", page.Feedback?.Text);
        await page.ImportAsync(picker);
        Assert.Equal("Imported 3 words.", page.Feedback?.Text);
        Assert.Equal(1003, store.Entries.Count);
        var result = new MemoryFile([]);
        await page.ExportAsync(new Picker(result));
        Assert.Equal(store.ExportCsv(), Encoding.UTF8.GetString(result.Bytes));
        Assert.Equal(InfoBarSeverity.Success, page.Feedback?.Kind);
    }
}
