// Copyright 2026 Google LLC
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
using WhisperJot.Core.Formatting;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.History;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Settings;

public sealed class DictionaryStoreTests : IDisposable
{
    private static readonly DateTimeOffset Epoch = DateTimeOffset.FromUnixTimeSeconds(1_780_000_000);

    private readonly TempLayout _temp = new();

    public void Dispose() => _temp.Dispose();

    private DictionaryStore Open() => new(_temp.Layout);

    private sealed record DictionaryVector(
        IReadOnlyList<VectorEntry> Entries,
        IReadOnlyList<string> Vocabulary,
        IReadOnlyList<Sanitized> Sanitized,
        IReadOnlyList<Pair> Spellings,
        IReadOnlyList<Pair> ReplacementRules,
        string ExportCsv,
        IReadOnlyList<Import> Imports,
        IReadOnlyList<Shape> CasingByShape);

    private sealed record VectorEntry(string Term, string? Misspelling, bool Starred, double CreatedAt, string Source, bool? EnforceCasing = null, bool MisspellingIsLearned = false);

    private sealed record Shape(string Term, bool Enforced, bool AtAdd);

    private sealed record Sanitized(IReadOnlyList<string> Extra, int MaxBytes, IReadOnlyList<string> Expect);

    private sealed record Pair(string Wrong, string Right);

    public sealed record Import(
        string Name, IReadOnlyList<string> Existing, string Csv, int ExpectImported,
        IReadOnlyList<ImportedPair> ExpectEntries, IReadOnlyList<bool?> ExpectCasing,
        IReadOnlyList<bool> ExpectStarred, IReadOnlyList<bool> ExpectLearned, IReadOnlyList<bool> ExpectChosen)
    {
        public override string ToString() => Name;
    }

    public sealed record ImportedPair(string Wrong, string Right);

    private static readonly DictionaryVector Vector = SharedVectors.Load<DictionaryVector>("dictionary.json");

    public static TheoryData<Import> Imports() => [.. Vector.Imports];

    private DictionaryStore OpenWith(IEnumerable<VectorEntry> entries)
    {
        var store = Open();
        store.Save(entries.Select(e => new DictionaryEntry(
            Guid.NewGuid(), e.Term, e.Misspelling, e.Starred, Epoch.AddSeconds(e.CreatedAt),
            Enum.Parse<DictionarySource>(e.Source, ignoreCase: true), e.EnforceCasing, e.MisspellingIsLearned)));
        return store;
    }

    [Fact]
    public void Pipeline_inputs_match_the_macOS_store()
    {
        using var store = OpenWith(Vector.Entries);

        Assert.Equal(Vector.Vocabulary, store.Vocabulary());
        foreach (var request in Vector.Sanitized)
        {
            Assert.Equal(request.Expect, store.SanitizedVocabulary(request.Extra, request.MaxBytes));
        }
        Assert.Equal(Vector.Spellings, store.Spellings().Select(r => new Pair(r.Wrong, r.Right)));
        Assert.Equal(Vector.ReplacementRules, store.ReplacementRules().Select(r => new Pair(r.Wrong, r.Right)));
        Assert.Equal(Vector.ExportCsv, store.ExportCsv());
        Assert.All(Vector.CasingByShape, s =>
        {
            Assert.Equal(s.Enforced, DictionaryEntry.CasingByShape(s.Term));
            Assert.Equal(s.AtAdd, DictionaryEntry.DefaultEnforcesCasing(s.Term));
        });
    }

    [Theory]
    [MemberData(nameof(Imports))]
    public void Csv_import_matches_the_macOS_store(Import vector)
    {
        using var store = OpenWith(vector.Existing.Select((term, i) => new VectorEntry(term, null, false, i, "manual")));

        Assert.Equal(new DictionaryImportResult(vector.ExpectImported, 0), store.ImportCsv(vector.Csv));
        Assert.Equal(vector.ExpectEntries, store.Entries.Select(e => new ImportedPair(e.Misspelling ?? "", e.Term)));
        Assert.Equal(vector.ExpectCasing, store.Entries.Select(e => e.EnforceCasing));
        Assert.Equal(vector.ExpectStarred, store.Entries.Select(e => e.Starred));
        Assert.Equal(vector.ExpectLearned, store.Entries.Select(e => e.MisspellingIsLearned));
        Assert.Equal(vector.ExpectChosen, store.Entries.Select(e => e.CasingIsChosen));
    }

    [Fact]
    public void Entries_persist_across_launches()
    {
        using (var store = Open())
        {
            Assert.True(store.Add("Kubernetes", "cooper netties"));
        }
        using var reopened = Open();
        var entry = Assert.Single(reopened.Entries);
        Assert.Equal("Kubernetes", entry.Term);
        Assert.Equal(DictionarySource.Manual, entry.Source);
    }

    [Fact]
    public void A_casing_toggle_survives_a_relaunch()
    {
        Guid id;
        using (var store = Open())
        {
            Assert.True(store.Add("iPhone"));
            id = store.Entries[0].Id;
            Assert.True(store.Entries[0].EnforcesCasing);
            store.ToggleCasing(id);
        }
        using var reopened = Open();
        var entry = Assert.Single(reopened.Entries);
        Assert.False(entry.EnforceCasing);
        Assert.False(entry.EnforcesCasing);
        Assert.DoesNotContain(reopened.ReplacementRules(), r => r.Wrong == "iPhone");
    }

    [Fact]
    public void Entries_saved_before_the_casing_flag_read_the_narrow_default()
    {
        Directory.CreateDirectory(_temp.Layout.Root);
        File.WriteAllText(Path.Combine(_temp.Layout.Root, "dictionary.json"),
            """{"entries":[{"id":"6f1a1e0c-6d1b-4b6e-9e0a-1b2c3d4e5f60","term":"GitHub","starred":false,"createdAt":"2026-08-01T10:00:00Z"},{"id":"0b9e5c3a-1111-4c2d-8e7f-222233334444","term":"Machine Learning","starred":false,"createdAt":"2026-08-01T10:00:00Z"}]}""");

        using var store = Open();

        Assert.All(store.Entries, e => Assert.Null(e.EnforceCasing));
        Assert.Equal([true, false], store.Entries.Select(e => e.EnforcesCasing));
    }

    [Fact]
    public void Entries_written_without_a_source_load_as_manual()
    {
        Directory.CreateDirectory(_temp.Layout.Root);
        File.WriteAllText(Path.Combine(_temp.Layout.Root, "dictionary.json"),
            """{"entries":[{"id":"6f1a1e0c-6d1b-4b6e-9e0a-1b2c3d4e5f60","term":"gRPC","starred":true,"createdAt":"2026-08-01T10:00:00Z"},{"id":"0b9e5c3a-1111-4c2d-8e7f-222233334444","term":"Zed","starred":false,"createdAt":"2026-08-01T10:00:00Z","source":"fromTheFuture"}]}""");

        using var store = Open();

        Assert.Equal([DictionarySource.Manual, DictionarySource.Manual], store.Entries.Select(e => e.Source));
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("kubernetes")]
    public void Add_rejects_empty_and_duplicate_terms(string term)
    {
        using var store = Open();
        store.Add("Kubernetes");
        Assert.False(store.Add(term));
        Assert.Single(store.Entries);
    }

    [Fact]
    public void Add_counts_characters_as_people_see_them()
    {
        using var store = Open();
        Assert.True(store.Add(string.Concat(Enumerable.Repeat("👩‍👩‍👧", 60))), "60 family emoji are 60 characters");
        Assert.False(store.Add(new string('x', 61)));
    }

    [Fact]
    public void A_typed_heard_as_that_is_the_term_is_dropped()
    {
        using var store = Open();
        Assert.True(store.Add("Kubernetes", "kubernetes"));
        Assert.True(store.Add("Mansour", new string('x', 61)));
        Assert.True(store.Add("gRPC", "  g rpc  "));

        var rules = store.Entries.ToDictionary(e => e.Term, e => e.Misspelling);
        Assert.Null(rules["Kubernetes"]);
        Assert.Null(rules["Mansour"]);
        Assert.Equal("g rpc", rules["gRPC"]);
    }

    [Fact]
    public void Learned_words_never_override_the_users_own()
    {
        using var store = Open();
        store.Add("Kubernetes", "cooper netties");

        Assert.Null(store.AddLearned("kubernetes"));
        Assert.Null(store.AddLearned("Kubernets", wrongForm: "Cooper Netties"));
        Assert.Null(store.AddLearned("two\nlines"));
        var learned = store.AddLearned("Mansour", wrongForm: "Mansur");
        Assert.NotNull(learned);
        Assert.Equal(DictionarySource.Auto, learned.Source);
        Assert.Equal("Mansur", learned.Misspelling);
        Assert.Null(store.AddLearned("Ammaar", wrongForm: "AMMAAR")?.Misspelling);
    }

    [Fact]
    public void Learned_entries_are_capped()
    {
        using var store = Open();
        for (var i = 0; i < DictionaryStore.MaxLearnedEntries; i++)
        {
            Assert.NotNull(store.AddLearned($"term{i}"));
        }
        Assert.Null(store.AddLearned("one-too-many"));
        Assert.True(store.Add("typed by hand"), "the cap only applies to learned words");
    }

    [Fact]
    public void Undo_removes_only_learned_entries()
    {
        using var store = Open();
        store.Add("manual");
        var learned = store.AddLearned("learned");
        var manual = store.Entries.Single(e => e.Term == "manual");

        Assert.Null(store.RemoveLearned(manual.Id));
        Assert.Equal("learned", store.RemoveLearned(learned!.Id)?.Term);
        Assert.Equal(["manual"], store.Entries.Select(e => e.Term));
    }

    [Fact]
    public void Starring_moves_a_term_to_the_front()
    {
        using var store = OpenWith([new("Older", null, false, 1, "manual"), new("Newer", null, false, 2, "manual")]);
        Assert.Equal(["Newer", "Older"], store.Vocabulary());

        store.ToggleStar(store.Entries.Single(e => e.Term == "Older").Id);

        Assert.Equal(["Older", "Newer"], store.Vocabulary());
    }

    [Fact]
    public void Changed_fires_on_writes_only()
    {
        using var store = Open();
        var changes = 0;
        store.Changed += (_, _) => changes++;
        store.Add("one");
        store.Add("one");
        store.Remove(Guid.NewGuid());
        Assert.Equal(1, changes);
    }

    [Fact]
    public void Export_then_import_round_trips()
    {
        using var source = Open();
        source.Add("Say \"hi\"", "hi");
        source.Add("Multi\nline");
        var csv = source.ExportCsv();

        using var temp = new TempLayout();
        using var target = new DictionaryStore(temp.Layout);
        Assert.Equal(2, target.ImportCsv(csv).Imported);
        Assert.Equal(["Say \"hi\"", "Multi\nline"], target.Entries.Select(e => e.Term));
        Assert.Equal(["hi", null], target.Entries.Select(e => e.Misspelling));
    }

    [Fact]
    public void Backup_keeps_legacy_casing_and_learned_term_ownership()
    {
        using var store = Open();
        store.Save([new DictionaryEntry(Guid.NewGuid(), "Silver Birch", null, false, Epoch),
                    new DictionaryEntry(Guid.NewGuid(), "iPhone", null, false, Epoch)]);
        var first = store.AddLearned("Apollo", "Atlas", enforceCasing: false);
        Assert.NotNull(first);
        Assert.NotNull(store.AddLearned("Atlas", enforceCasing: false));
        store.ToggleStar(first.Id);
        var csv = store.ExportCsv();
        store.Save([]);
        Assert.Equal(new DictionaryImportResult(4, 0), store.ImportCsv(csv));
        Assert.Equal("silver birch iPhone Apollo", ReplacementEngine.Apply(store.ReplacementRules(), "silver birch iphone Atlas"));
        Assert.Equal([DictionarySource.Csv, DictionarySource.Csv, DictionarySource.Auto, DictionarySource.Auto],
            store.Entries.Select(e => e.Source));
        Assert.Equal(new DictionaryImportResult(0, 0), store.ImportCsv(csv));
    }

    [Fact]
    public void Restored_aliases_allow_independent_corrections_but_still_reject_duplicate_renames()
    {
        using var store = Open();
        const string Csv = "term,misspelling,casing,starred,learned,casing_chosen\nσ,First,,,,\nς,Second,,,,";
        Assert.Equal(new DictionaryImportResult(2, 0), store.ImportCsv(Csv));
        var first = store.Entries[0];
        var second = store.Entries[1];
        Assert.True(store.Update(first.Id, first.Term, "one"));
        Assert.True(store.Update(second.Id, second.Term, "two"));
        Assert.False(store.Update(first.Id, second.Term, "merged"));
        Assert.Equal(["one", "two"], store.Entries.Select(e => e.Misspelling));
    }

    [Fact]
    public void Ordinary_csv_keeps_native_duplicates_and_ignores_unrelated_columns()
    {
        using var store = Open();
        const string Csv = "term,misspelling,casing,starred,learned,casing_chosen,other\nσ,First,,,,,on\nς,Second";
        Assert.Equal(new DictionaryImportResult(1, 0), store.ImportCsv(Csv));
        var entry = Assert.Single(store.Entries);
        Assert.Equal(DictionarySource.Csv, entry.Source);
        Assert.Equal("First", entry.Misspelling);
    }

    [Fact]
    public void Update_edits_in_place_and_promotes_auto_entries()
    {
        using var store = Open();
        var learned = store.AddLearned("Kubernetes", wrongForm: "cooper netties", enforceCasing: true);
        Assert.NotNull(learned);
        store.ToggleStar(learned.Id);
        store.Add("Docker");

        Assert.False(store.Update(learned.Id, "   ", null));
        Assert.False(store.Update(learned.Id, new string('x', 61), null));
        Assert.False(store.Update(learned.Id, "docker", null));

        Assert.True(store.Update(learned.Id, "K8s", "kate s"));
        var edited = Assert.Single(store.Entries, e => e.Id == learned.Id);
        Assert.Equal("K8s", edited.Term);
        Assert.Equal("kate s", edited.Misspelling);
        Assert.True(edited.Starred);
        Assert.True(edited.EnforceCasing);
        Assert.Equal(DictionarySource.Manual, edited.Source);

        Assert.True(store.Update(learned.Id, "K8s", "k8s"));
        Assert.Null(store.Entries.Single(e => e.Id == learned.Id).Misspelling);
        Assert.True(store.Update(learned.Id, "K8s", "line\none"));
        Assert.Null(store.Entries.Single(e => e.Id == learned.Id).Misspelling);
    }

    [Fact]
    public void Words_past_the_import_limit_are_counted_and_a_second_import_adds_them()
    {
        using var store = Open();
        const int limit = DictionaryStore.MaxImportedEntries;
        var csv = string.Join('\n', Enumerable.Range(0, limit + 3).Select(i => $"word{i},")) + $"\nWORD{limit},";
        Assert.Equal(new DictionaryImportResult(limit, 3), store.ImportCsv(csv));
        Assert.Equal(new DictionaryImportResult(3, 0), store.ImportCsv(csv));
    }

    [Fact]
    public void Editing_a_term_moves_a_default_casing_but_keeps_a_chosen_one()
    {
        using var store = Open();
        store.Add("iphone");
        var id = store.Entries[0].Id;
        Assert.True(store.Update(id, "iPhone", null));
        Assert.True(store.Entries[0].EnforceCasing);

        store.ToggleCasing(id);
        Assert.True(store.Update(id, "iPhones", null));
        Assert.False(store.Entries[0].EnforceCasing);
        // Off is also the default for "iphone", which must not make the choice look like one.
        Assert.True(store.Update(id, "iphone", null));
        Assert.True(store.Update(id, "iPhone", null));
        Assert.False(store.Entries[0].EnforceCasing);
    }

    [Fact]
    public void Files_from_Excel_decode()
    {
        const string text = "term\tmisspelling\nZoë\tzoey";
        Assert.Equal(text, DictionaryStore.DecodeCsv(Encoding.UTF8.GetBytes(text)));
        Assert.Equal(text, DictionaryStore.DecodeCsv(Encoding.Latin1.GetBytes(text)));
        Assert.Equal(text, DictionaryStore.DecodeCsv([.. Encoding.Unicode.Preamble, .. Encoding.Unicode.GetBytes(text)]));
        Assert.Equal(text, DictionaryStore.DecodeCsv([.. Encoding.BigEndianUnicode.Preamble, .. Encoding.BigEndianUnicode.GetBytes(text)]));
        Assert.Null(DictionaryStore.DecodeCsv(Encoding.Unicode.GetBytes(text))); // no BOM: refused, not garbled
    }

    [Fact]
    public void AddLearnedMisspelling_respects_user_choices()
    {
        using var store = Open();
        store.Add("Kubernetes");
        store.Add("Ammaar", "Amar");
        store.Add("MANSOUR");

        var attached = store.AddLearnedMisspelling("Kubernetes", "cooper netties");
        Assert.NotNull(attached);
        Assert.Equal("cooper netties", attached.Misspelling);
        Assert.Equal(DictionarySource.Manual, attached.Source);

        Assert.Null(store.AddLearnedMisspelling("Ammaar", "Ammer"));
        Assert.Null(store.AddLearnedMisspelling("Mansour", "Mansur"));

        store.Add("Other");
        Assert.Null(store.AddLearnedMisspelling("Other", "Cooper Netties"));
    }

    [Fact]
    public void Screen_hints_are_reserved_inside_the_hundred_term_budget_without_evicting_starred()
    {
        using var store = Open();
        for (var i = 0; i < 5; i++)
        {
            store.Add($"Star{i}");
            var id = store.Entries.Single(e => e.Term == $"Star{i}").Id;
            store.ToggleStar(id);
        }
        for (var i = 0; i < 100; i++)
        {
            store.Add($"Word{i}");
        }
        var screen = Enumerable.Range(0, 20).Select(i => $"Screen{i}").ToList();
        var vocab = store.SanitizedVocabulary(screen);
        Assert.Equal(DictionaryStore.MaxVocabularyTerms, vocab.Count);
        for (var i = 0; i < 5; i++)
        {
            Assert.Contains($"Star{i}", vocab);
        }
        foreach (var term in screen)
        {
            Assert.Contains(term, vocab);
        }
    }

    [Fact]
    public void Gemini_budget_reserves_hints_without_changing_other_engines()
    {
        using var store = Open();
        store.Save(Enumerable.Range(0, 1010).Select(i =>
            new DictionaryEntry(Guid.NewGuid(), $"x{i}", null, i == 1009, Epoch)));
        IDictionarySource source = store;
        var terms = source.GeminiVocabulary([]);
        Assert.Equal(1000, terms.Count);
        Assert.Equal("x1009", terms[0]);
        Assert.Equal("x998", terms[^1]);
        Assert.Equal(100, source.SanitizedVocabulary([]).Count);
        var hints = Enumerable.Range(0, 35).Select(i => $"h{i}").ToArray();
        Assert.Equal(terms.Take(970).Concat(hints.Take(30)), source.GeminiVocabulary(hints));
        store.Save(store.Entries.Select(e => e with { Starred = true }));
        Assert.Equal(source.GeminiVocabulary([]), source.GeminiVocabulary(hints));
    }

    [Fact]
    public void Gemini_budget_counts_utf8_bytes_and_one_separator_per_term()
    {
        using var store = Open();
        store.Save(Enumerable.Range(0, 600).Select(i =>
            new DictionaryEntry(Guid.NewGuid(), $"你好世界{(char)(0x4E00 + i)}", null, i == 599, Epoch)));
        var terms = store.GeminiVocabulary([]);
        Assert.Equal(store.Entries[^1].Term, terms[0]);
        Assert.Equal(512, terms.Count);
        Assert.Equal(8192, terms.Sum(t => Encoding.UTF8.GetByteCount(t) + 1));
        Assert.Equal(100, store.SanitizedVocabulary().Count);
    }

    [Fact]
    public void Dictionary_keys_keep_the_display_spelling_and_backups_keep_legacy_aliases()
    {
        using var store = Open();
        Assert.Equal(new DictionaryImportResult(1, 0), store.ImportCsv("Cafe\u0301\nCafé"));
        var entry = Assert.Single(store.Entries);
        Assert.Equal("Cafe\u0301", entry.Term);
        Assert.Equal(entry.Id, store.EnforceLearnedCasing("Café")?.Id);
        Assert.Equal(entry.Id, store.AddLearnedMisspelling("Café", "Coffee")?.Id);
        Assert.Null(store.AddLearned("CAFÉ"));
        Assert.Null(store.AddLearned("Other", "Café"));
        Assert.Equal(["Cafe\u0301", "Other"], store.GeminiVocabulary(["CAFÉ", "Other"]));

        store.Save([]);
        const string Backup = "term,misspelling,casing,starred,learned,casing_chosen,term_learned\nCafé,First\nCafe\u0301,Second";
        Assert.Equal(new DictionaryImportResult(2, 0), store.ImportCsv(Backup));
        Assert.Equal(new DictionaryImportResult(0, 0), store.ImportCsv(store.ExportCsv()));
        Assert.Equal(["First", "Second"], store.Entries.Select(e => e.Misspelling));
    }

    [Theory]
    [InlineData("ⓐⒷc")]
    [InlineData("ⅰⅫ")]
    [InlineData("ªX")]
    [InlineData("ʰⒷ")]
    [InlineData("x🅰")]
    public void Shape_uses_unicode_case_properties(string term)
    {
        Assert.True(DictionaryEntry.CasingByShape(term));
        Assert.True(DictionaryEntry.DefaultEnforcesCasing(term));
        Assert.False(DictionaryEntry.CasingByShape("Ⓑⓐ"));
        Assert.True(DictionaryEntry.DefaultEnforcesCasing("Ⓑ water"));
    }

    [Fact]
    public void Csv_switches_and_headers_do_not_confuse_long_s_with_ascii()
    {
        using var store = Open();
        Assert.Equal(new DictionaryImportResult(3, 0), store.ImportCsv("phraſe\niPhone,,falſe\ngRPC,,FALSE"));
        Assert.Equal("phraſe", store.Entries[0].Term);
        Assert.True(store.Entries[1].EnforcesCasing);
        Assert.False(store.Entries[2].EnforcesCasing);
    }

    [Theory]
    [InlineData('\v')]
    [InlineData('\f')]
    public void Vertical_whitespace_does_not_make_a_learned_term_or_spelling_rule(char separator)
    {
        using var store = Open();
        var split = $"cooper{separator}netties";
        Assert.Null(store.AddLearned(split));
        Assert.Equal(1, store.ImportCsv($"Kubernetes,\"{split}\"").Imported);
        Assert.Null(Assert.Single(store.Entries).Misspelling);
    }

    [Fact]
    public void Deferred_learned_and_imported_rows_keep_their_ids_through_replay()
    {
        using (var seed = Open())
        {
            Assert.True(seed.Add("Existing"));
        }
        DictionaryStore store;
        Guid learned;
        Guid imported;
        using (Unreadable.Hold(Path.Combine(_temp.Layout.Root, "dictionary.json")))
        {
            store = Open();
            learned = Assert.IsType<DictionaryEntry>(store.AddLearned("Learned")).Id;
            Assert.Equal(new DictionaryImportResult(2, 0, Saved: false), store.ImportCsv("Existing\nImported"));
            imported = store.Entries[^1].Id;
            store.ToggleStar(learned);
            Assert.True(store.Update(imported, "Edited", null));
        }
        using (store)
        {
            Assert.False(store.Add("Existing"));
        }
        using var reopened = Open();
        Assert.Equal(["Existing", "Learned", "Edited"], reopened.Entries.Select(e => e.Term));
        Assert.Equal(learned, reopened.Entries[1].Id);
        Assert.True(reopened.Entries[1].Starred);
        Assert.Equal(imported, reopened.Entries[2].Id);
    }

    [Fact]
    public void Deferred_rename_of_a_duplicate_import_preserves_both_rows_and_all_manual_edits()
    {
        DictionaryEntry original;
        using (var seed = Open())
        {
            Assert.True(seed.Add("Existing", "Original"));
            original = Assert.Single(seed.Entries);
        }
        DictionaryStore store;
        DictionaryEntry edited;
        using (Unreadable.Hold(Path.Combine(_temp.Layout.Root, "dictionary.json")))
        {
            store = Open();
            Assert.Equal(new DictionaryImportResult(1, 0, Saved: false), store.ImportCsv("Existing,Imported"));
            var id = Assert.Single(store.Entries).Id;
            store.ToggleStar(id);
            Assert.True(store.Update(id, "Existing", "Manual"));
            store.ToggleCasing(id);
            Assert.True(store.Update(id, "Edited", "Manual"));
            edited = Assert.Single(store.Entries);
            Assert.True(edited.Starred && edited.CasingIsChosen && edited.EnforcesCasing);
        }
        using (store)
        {
            Assert.True(store.TrySave());
            Assert.Equal([original, edited], store.Entries);
        }
        using var reopened = Open();
        Assert.Equal([original, edited], reopened.Entries);
    }

    [Fact]
    public void A_conflicting_deferred_edit_remains_available_to_rename_without_overwriting_the_disk_row()
    {
        DictionaryEntry original;
        using (var seed = Open())
        {
            Assert.True(seed.Add("Existing", "Original"));
            original = Assert.Single(seed.Entries);
        }
        DictionaryStore store;
        DictionaryEntry edited;
        using (Unreadable.Hold(Path.Combine(_temp.Layout.Root, "dictionary.json")))
        {
            store = Open();
            Assert.False(store.ImportCsv("Existing").Saved);
            var id = Assert.Single(store.Entries).Id;
            Assert.True(store.Update(id, "Existing", "Manual"));
            edited = Assert.Single(store.Entries);
        }
        using (store)
        {
            Assert.False(store.TrySave());
            Assert.Equal(edited, Assert.Single(store.Entries));
            using var onDisk = Open();
            Assert.Equal(original, Assert.Single(onDisk.Entries));
            Assert.True(store.Update(edited.Id, "Resolved", "Manual"));
            Assert.True(store.TrySave());
        }
        using var reopened = Open();
        Assert.Equal([original, edited with { Term = "Resolved" }], reopened.Entries);
    }

    [Fact]
    public void Retrying_a_blocked_import_saves_the_same_entries_even_if_there_are_no_new_rows()
    {
        using var store = Open();
        var staging = Path.Combine(_temp.Layout.Root, "dictionary.json.tmp");
        Directory.CreateDirectory(staging);
        Assert.Equal(new DictionaryImportResult(1, 0, Saved: false), store.ImportCsv("Apollo"));
        var added = Assert.Single(store.Entries);
        Assert.Equal(new DictionaryImportResult(0, 0, Saved: false), store.ImportCsv("Apollo"));
        Directory.Delete(staging);
        Assert.Equal(new DictionaryImportResult(0, 0), store.ImportCsv("Apollo"));
        using var reopened = Open();
        Assert.Equal(added, Assert.Single(reopened.Entries));
    }

    [Fact]
    public void A_manual_edit_can_be_saved_after_a_refused_write()
    {
        using var store = Open();
        var staging = Path.Combine(_temp.Layout.Root, "dictionary.json.tmp");
        Directory.CreateDirectory(staging);
        Assert.True(store.Add("Apollo"));
        Assert.False(store.TrySave());
        Directory.Delete(staging);
        Assert.True(store.TrySave());
        using var reopened = Open();
        Assert.Equal(Assert.Single(store.Entries), Assert.Single(reopened.Entries));
    }
}
