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
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;

namespace WhisperJot.Core.Tests.Settings;

internal static class Interchange
{
    internal static string Folder => Environment.GetEnvironmentVariable("JOT_CSV_DIR")
        ?? throw new InvalidOperationException("Run scripts/verify.sh to generate the CSV fixtures.");

    internal static string Read(string path) => DictionaryStore.DecodeCsv(File.ReadAllBytes(path))
        ?? throw new InvalidDataException(path);

    internal static DictionaryEntry[] Corpus()
    {
        using var doc = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(Folder, "rows.json")));
        var entries = doc.RootElement.EnumerateArray().Select(row => new DictionaryEntry(
            Guid.NewGuid(), row[0].GetString()!, row[1].GetString(), row[3].GetString() == "on",
            DateTimeOffset.UnixEpoch, row[6].GetString() == "on" ? DictionarySource.Auto : DictionarySource.Manual,
            row[2].GetString() == "on",
            row[4].GetString() == "on", row[5].GetString() == "on")).ToArray();
        Assert.Equal(820, entries.Length);
        return entries;
    }
}

// Runs first so Swift imports the exact output from the C# store.
public sealed class DictionaryExportTests
{
    [Fact(Explicit = true)]
    public void Export_for_both_platforms()
    {
        using var temp = new TempLayout();
        using var store = new DictionaryStore(temp.Layout, new FakeTimeProvider());
        store.Save(Interchange.Corpus());
        File.WriteAllText(Path.Combine(Interchange.Folder, "windows-terms.csv"), store.ExportCsv(), Encoding.UTF8);
        // A pre-normalization Windows backup can contain both spellings.
        // New additions reject the duplicate, but exporting must retain both.
        store.Save([
            new DictionaryEntry(Guid.NewGuid(), "Ångstrom", "First", false, DateTimeOffset.UnixEpoch),
            new DictionaryEntry(Guid.NewGuid(), "A\u030Angstrom", "Second", false, DateTimeOffset.UnixEpoch),
        ]);
        File.WriteAllText(Path.Combine(Interchange.Folder, "windows-keys.csv"), store.ExportCsv(), Encoding.UTF8);
    }
}

public sealed class CsvVerificationTests
{
    [Theory(Explicit = true)]
    [InlineData("windows")]
    [InlineData("swift")]
    public void Exported_rows_keep_their_seven_fields(string source)
    {
        var csv = Interchange.Read(Path.Combine(Interchange.Folder, source + "-terms.csv"));
        using var temp = new TempLayout();
        using (var store = new DictionaryStore(temp.Layout, new FakeTimeProvider()))
        {
            Assert.Equal(new DictionaryImportResult(820, 0), store.ImportCsv(csv));
            var first = store.Entries.ToArray();
            Assert.Equal(new DictionaryImportResult(0, 0), store.ImportCsv(csv));
            Assert.Equal(first, store.Entries);
        }
        using var reopened = new DictionaryStore(temp.Layout);
        Assert.Equal(Interchange.Corpus().Select(Fields), reopened.Entries.Select(Fields));
    }

    private static (string, string?, bool?, bool, bool, bool, bool) Fields(DictionaryEntry e) =>
        (e.Term, e.Misspelling, e.EnforceCasing, e.Starred, e.HasLearnedMisspelling, e.CasingIsChosen, e.Source == DictionarySource.Auto);

    [Fact(Explicit = true)]
    public void Distinct_Swift_keys_survive_import()
    {
        using var temp = new TempLayout();
        using var store = new DictionaryStore(temp.Layout);
        var result = store.ImportCsv(Interchange.Read(Path.Combine(Interchange.Folder, "swift-keys.csv")));
        Assert.Equal(new DictionaryImportResult(2, 0), result);
        Assert.Equal(["σ", "ς"], store.Entries.Select(e => e.Term));
        Assert.Equal(["First", "Second"], store.Entries.Select(e => e.Misspelling));
    }

    [Fact(Explicit = true)]
    public void Excel_dialects_preserve_quotes_and_line_breaks()
    {
        using var temp = new TempLayout();
        using var store = new DictionaryStore(temp.Layout);
        var paths = Directory.GetFiles(Interchange.Folder, "dialect-*");
        Assert.Equal(30, paths.Length);
        foreach (string path in paths)
        {
            store.Save([]);
            Assert.Equal(new DictionaryImportResult(4, 0), store.ImportCsv(Interchange.Read(path)));
            Assert.Equal(["Zoë,River", "Zoë\tRiver", "Zoë\r\nRiver", "Zoë\"C\"River"], store.Entries.Select(e => e.Term));
            Assert.All(store.Entries, e => Assert.True(e is
                { Misspelling: "zoe, \"here\"", EnforceCasing: true, Starred: true, CasingIsChosen: true }, path));
        }
    }

    [Fact(Explicit = true)]
    public void Reimport_fills_the_next_page_without_replacing_existing_terms()
    {
        using var temp = new TempLayout();
        using (var store = new DictionaryStore(temp.Layout))
        {
            Assert.True(store.Add("Existing", "unchanged"));
        }
        var csv = Interchange.Read(Path.Combine(Interchange.Folder, "limit.csv"));
        int soFar = 0;
        foreach (int take in new[] { 1000, 1000, 3, 0 })
        {
            using var store = new DictionaryStore(temp.Layout);
            soFar += take;
            Assert.Equal(new DictionaryImportResult(take, 2003 - soFar), store.ImportCsv(csv));
            Assert.Equal(soFar + 1, store.Entries.Count);
            Assert.Equal("unchanged", store.Entries[0].Misspelling);
            for (int i = 0; i < soFar; i++)
            {
                string number = i.ToString(CultureInfo.InvariantCulture);
                Assert.Equal("Term" + number, store.Entries[i + 1].Term);
                Assert.Equal("First" + number, store.Entries[i + 1].Misspelling);
            }
        }
    }

    [Fact]
    public void Restore_preserves_the_effective_casing_of_a_legacy_phrase()
    {
        using var temp = new TempLayout();
        using var store = new DictionaryStore(temp.Layout);
        store.Save([new DictionaryEntry(Guid.NewGuid(), "Silver Birch", null, false, DateTimeOffset.UnixEpoch)]);
        CheckCorrection(store, "silver birch", "silver birch");
    }

    [Fact]
    public void Restore_preserves_a_starred_learned_correction()
    {
        using var temp = new TempLayout();
        using var store = new DictionaryStore(temp.Layout);
        var first = store.AddLearned("Apollo", "Atlas", enforceCasing: false);
        Assert.NotNull(first);
        Assert.NotNull(store.AddLearned("Atlas", enforceCasing: false));
        store.ToggleStar(first.Id);
        CheckCorrection(store, "Atlas", "Apollo");
    }

    private static void CheckCorrection(DictionaryStore store, string input, string expected)
    {
        Assert.Equal(expected, ReplacementEngine.Apply(store.ReplacementRules(), input));
        string csv = store.ExportCsv();
        int count = store.Entries.Count;
        store.Save([]);
        Assert.Equal(new DictionaryImportResult(count, 0), store.ImportCsv(csv));
        Assert.Equal(expected, ReplacementEngine.Apply(store.ReplacementRules(), input));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void An_acknowledged_import_survives_reopen(bool refuseWrite)
    {
        // AtomicFile writes the sibling .tmp before replacing the document.
        // Directory.CreateDirectory, .NET 10 reference, reviewed 2026-12-26.
        using var temp = new TempLayout();
        string staging = Path.Combine(temp.Layout.Root, "dictionary.json.tmp");
        using (var store = new DictionaryStore(temp.Layout))
        {
            Assert.True(store.Add("Existing"));
            if (refuseWrite)
            {
                Directory.CreateDirectory(staging);
            }
            Assert.Equal(new DictionaryImportResult(1, 0, Saved: !refuseWrite), store.ImportCsv("term,misspelling\nApollo,Atlas"));
            Assert.Equal("Apollo", ReplacementEngine.Apply(store.ReplacementRules(), "Atlas"));
        }
        using var reopened = new DictionaryStore(temp.Layout);
        Assert.Equal(refuseWrite ? ["Existing"] : new[] { "Existing", "Apollo" }, reopened.Entries.Select(e => e.Term));
    }
}
