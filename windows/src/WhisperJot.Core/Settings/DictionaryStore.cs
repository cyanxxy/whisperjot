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

using System.Collections.Frozen;
using System.Globalization;
using System.Text;
using System.Text.Json.Serialization;
using System.Text.Unicode;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Text;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Settings;

/// <summary>Where a Dictionary entry came from.</summary>
public enum DictionarySource
{
    /// <summary>Typed by the user.</summary>
    Manual,
    /// <summary>Imported from a CSV file.</summary>
    Csv,
    /// <summary>Learned from the user's own edit. The only kind undo may remove.</summary>
    Auto,
}

/// <summary>Stable names for <see cref="DictionarySource"/>.</summary>
internal static class DictionarySourceIds
{
    public static string StableId(DictionarySource source) => source switch
    {
        DictionarySource.Manual => "manual",
        DictionarySource.Csv => "csv",
        DictionarySource.Auto => "auto",
        _ => throw new ArgumentOutOfRangeException(nameof(source), source, null),
    };

    public static bool TryParse(string? id, out DictionarySource source)
    {
        foreach (var candidate in Enum.GetValues<DictionarySource>())
        {
            if (string.Equals(StableId(candidate), id, StringComparison.Ordinal))
            {
                source = candidate;
                return true;
            }
        }
        source = default;
        return false;
    }
}

/// <summary>A term the user wants spelled their way.</summary>
/// <param name="Id">The entry id.</param>
/// <param name="Term">The correct term ("Kubernetes", "gRPC"), 1–60 characters.</param>
/// <param name="Misspelling">What the model tends to produce instead ("cooper netties"), if known.</param>
/// <param name="Starred">Starred terms get priority in the request.</param>
/// <param name="CreatedAt">When it was added; newer terms come first after starred ones.</param>
/// <param name="Source">Where it came from.</param>
/// <param name="EnforceCasing">
/// Whether the term's own casing is written over the model's ("iphone" →
/// "iPhone"). Null means the term's shape decides (<see cref="CasingByShape"/>):
/// entries saved before this existed read that way.
/// </param>
/// <param name="MisspellingIsLearned">
/// The misspelling came from an edit the learner watched, not from the user: a
/// guess even on an entry the user wrote.
/// </param>
/// <param name="CasingIsChosen">The user flipped the casing toggle, so no later edit may re-derive it.</param>
public sealed record DictionaryEntry(
    Guid Id,
    string Term,
    string? Misspelling,
    bool Starred,
    DateTimeOffset CreatedAt,
    [property: JsonConverter(typeof(DictionarySourceJsonConverter))] DictionarySource Source = DictionarySource.Manual,
    bool? EnforceCasing = null,
    bool MisspellingIsLearned = false,
    bool CasingIsChosen = false)
{
    /// <summary>Whether the wrong form is the learner's guess rather than the user's word.</summary>
    [JsonIgnore]
    internal bool HasLearnedMisspelling =>
        !string.IsNullOrEmpty(Misspelling) && (Source == DictionarySource.Auto || MisspellingIsLearned);

    /// <summary>Whether a casing rule is applied for this term.</summary>
    [JsonIgnore]
    public bool EnforcesCasing => EnforceCasing ?? CasingByShape(Term);

    /// <summary>
    /// The casing an entry gets when it says nothing, identical to macOS: on only
    /// for mixed case inside a word ("gRPC", "iPhone", "GitHub"). Deliberately
    /// narrow, because entries saved before the flag existed read it; widening
    /// it would start rewriting text on update. Pinned by shared/vectors/dictionary.json.
    /// </summary>
    public static bool CasingByShape(string term)
    {
        ArgumentNullException.ThrowIfNull(term);
        var elements = TextElements.Split(term);
        var words = new List<List<string>>();
        var word = new List<string>();
        foreach (var element in elements)
        {
            if (!TextElements.IsWhitespace(element))
            {
                word.Add(element);
                continue;
            }
            if (word.Count > 0)
            {
                words.Add(word);
                word = [];
            }
        }
        if (word.Count > 0)
        {
            words.Add(word);
        }
        return words.Any(w => w.Any(TextElements.IsLowercase) && w.Skip(1).Any(TextElements.IsUppercase));
    }

    /// <summary>
    /// The casing stored for a term added or imported now: <see cref="CasingByShape"/>
    /// plus a capitalised name of several words ("Meta Muse"). macOS also turns it
    /// on for one capitalised word its spelling dictionary does not know ("Mansour");
    /// with no lexicon here, the user does that on the row.
    /// </summary>
    public static bool DefaultEnforcesCasing(string term)
    {
        ArgumentNullException.ThrowIfNull(term);
        if (CasingByShape(term))
        {
            return true;
        }
        var elements = TextElements.Split(term);
        return elements.Any(TextElements.IsUppercase) && elements.Any(TextElements.IsWhitespace);
    }
}


/// <summary>What a CSV import did.</summary>
/// <param name="Imported">How many entries were added.</param>
/// <param name="LeftOut">
/// New words past <see cref="DictionaryStore.MaxImportedEntries"/>. Importing the same
/// file again picks them up, because the ones already here are skipped.
/// </param>
/// <param name="Saved">Whether the resulting Dictionary is on disk.</param>
public readonly record struct DictionaryImportResult(int Imported, int LeftOut, bool Saved = true);

/// <summary>The on-disk shape of dictionary.json.</summary>
internal sealed record DictionaryDocument
{
    public IReadOnlyList<DictionaryEntry> Entries { get; init; } = [];
}

/// <summary>
/// The user's Dictionary, persisted as dictionary.json. It feeds three
/// pipeline inputs: vocabulary for the recogniser and the cleanup prompt,
/// spelling hints for the prompt, and deterministic replacement rules applied
/// after the model. Thread-safe; reads never block.
/// </summary>
public sealed class DictionaryStore : IDictionarySource, IDisposable
{
    /// <summary>The longest term, in characters (user-perceived, not UTF-16 units).</summary>
    public const int MaxTermLength = 60;

    /// <summary>
    /// Learned entries are capped so a long-lived install's Dictionary stays
    /// readable. The cap is larger than the 100-term vocabulary, so it is
    /// <see cref="Prioritized"/> that keeps the user's own terms in the request.
    /// </summary>
    public const int MaxLearnedEntries = 200;

    /// <summary>Vocabulary terms sent per request.</summary>
    public const int MaxVocabularyTerms = 100;

    /// <summary>Spelling hints sent per cleanup prompt.</summary>
    public const int MaxSpellings = 10;

    /// <summary>The default byte ceiling for <see cref="SanitizedVocabulary"/>.</summary>
    public const int DefaultVocabularyBytes = 2_048;

    /// <summary>New entries one import adds at most.</summary>
    public const int MaxImportedEntries = 1_000;

    private static readonly FrozenSet<string> HeaderWords = FrozenSet.Create(StringComparer.Ordinal, "term", "word", "phrase");

    private readonly JsonDocumentFile<DictionaryDocument> _file;
    private readonly TimeProvider _time;

    /// <summary>Loads the Dictionary from <paramref name="layout"/>'s data folder (empty when absent).</summary>
    public DictionaryStore(FileLayout layout, TimeProvider? time = null, ILogger<DictionaryStore>? logger = null)
    {
        ArgumentNullException.ThrowIfNull(layout);
        _time = time ?? TimeProvider.System;
        _file = new JsonDocumentFile<DictionaryDocument>(
            Path.Combine(layout.Root, "dictionary.json"),
            SettingsJsonContext.Default.DictionaryDocument,
            static () => new DictionaryDocument(),
            (ILogger?)logger ?? NullLogger.Instance,
            _time, reconcile: Reconcile);
    }

    // A provisional import may collide on its original term, then be
    // renamed before the disk becomes readable. Recover the final row by
    // identity, without replacing an existing entry with the same term.
    private static DictionaryDocument? Reconcile(DictionaryDocument loaded, DictionaryDocument pending)
    {
        var known = loaded.Entries.Select(e => e.Id).ToHashSet();
        var rows = loaded.Entries.ToList();
        foreach (var entry in pending.Entries)
        {
            if (known.Contains(entry.Id))
            {
                continue;
            }
            var match = rows.FirstOrDefault(e => SameTerm(e.Term, entry.Term));
            if (match is not null)
            {
                if (entry.Misspelling != match.Misspelling || entry.Starred != match.Starred
                    || entry.EnforcesCasing != match.EnforcesCasing || entry.CasingIsChosen != match.CasingIsChosen)
                {
                    return null;
                }
                continue;
            }
            if (entry.Source == DictionarySource.Auto
                && (rows.Count(e => e.Source == DictionarySource.Auto) >= MaxLearnedEntries
                    || (entry.Misspelling is { } wrong && IsClaimed(wrong, rows))))
            {
                return null;
            }
            rows.Add(entry);
        }
        return loaded with { Entries = rows };
    }

    /// <summary>
    /// Raised after every write. Words arrive from outside the Dictionary view
    /// (learned from an edit, undone from the pill), so an open view must hear about them.
    /// </summary>
    public event EventHandler? Changed;

    /// <summary>Every entry, in stored order.</summary>
    public IReadOnlyList<DictionaryEntry> Entries => _file.Current.Entries;

    /// <summary>Retries a pending write and reports whether the current Dictionary is saved.</summary>
    public bool TrySave() => _file.Save();

    /// <summary>Replaces every entry.</summary>
    public void Save(IEnumerable<DictionaryEntry> entries)
    {
        ArgumentNullException.ThrowIfNull(entries);
        var list = entries.ToList();
        Mutate(_ => list);
    }

    /// <summary>Adds a typed term; false when it is empty, too long, or already there (case-insensitively).</summary>
    public bool Add(string term, string? misspelling = null, bool? enforceCasing = null)
    {
        ArgumentNullException.ThrowIfNull(term);
        var trimmed = term.Trim();
        if (!IsValidLength(trimmed))
        {
            return false;
        }
        var added = false;
        // A replay after a refused read must keep the ID that subsequent edits refer to.
        var entry = NewEntry(trimmed, UsableMisspelling(misspelling, trimmed), DictionarySource.Manual,
            enforceCasing ?? DictionaryEntry.DefaultEnforcesCasing(trimmed));
        Mutate(entries =>
        {
            added = !entries.Any(e => SameTerm(e.Term, trimmed));
            return added ? [.. entries, entry] : entries;
        });
        return added;
    }

    /// <summary>
    /// Updates an existing entry's term and/or "heard as" misspelling in place,
    /// preserving its star, timestamp and casing toggle. A casing flag that was
    /// only the old term's default follows the new term ("iphone" → "iPhone"
    /// turns it on); one the user flipped stays. Editing a learned entry
    /// promotes it to manual so the user's change takes user priority.
    /// </summary>
    /// <returns>
    /// False if the entry is missing, the term is empty or over-long, or
    /// another entry already owns that term (case-insensitively).
    /// </returns>
    public bool Update(Guid id, string term, string? misspelling)
    {
        ArgumentNullException.ThrowIfNull(term);
        var trimmed = term.Trim();
        if (!IsValidLength(trimmed))
        {
            return false;
        }
        var updated = false;
        Mutate(entries =>
        {
            updated = false;
            var match = entries.FirstOrDefault(e => e.Id == id);
            // Backup aliases can compare equal here. Editing just the
            // correction doesn't need to claim the term again.
            if (match is null || (!string.Equals(match.Term, trimmed, StringComparison.Ordinal)
                && entries.Any(e => e.Id != id && SameTerm(e.Term, trimmed))))
            {
                return entries;
            }
            var cleanMisspelling = UsableMisspelling(misspelling, trimmed);
            updated = true;
            if (string.Equals(match.Term, trimmed, StringComparison.Ordinal)
                && string.Equals(match.Misspelling, cleanMisspelling, StringComparison.Ordinal))
            {
                return entries;
            }
            var followsDefault = !match.CasingIsChosen
                && !string.Equals(match.Term, trimmed, StringComparison.Ordinal)
                && match.EnforceCasing == DictionaryEntry.DefaultEnforcesCasing(match.Term);
            var next = match with
            {
                Term = trimmed,
                Misspelling = cleanMisspelling,
                // Renaming the term says nothing about a wrong form left as it was.
                MisspellingIsLearned = match.HasLearnedMisspelling
                    && string.Equals(match.Misspelling, cleanMisspelling, StringComparison.Ordinal),
                EnforceCasing = followsDefault ? DictionaryEntry.DefaultEnforcesCasing(trimmed) : match.EnforceCasing,
                Source = match.Source == DictionarySource.Auto ? DictionarySource.Manual : match.Source,
            };
            return [.. entries.Select(e => e.Id == id ? next : e)];
        });
        return updated;
    }

    /// <summary>Removes the entry with <paramref name="id"/>.</summary>
    public void Remove(Guid id) => Mutate(entries => entries.Any(e => e.Id == id) ? [.. entries.Where(e => e.Id != id)] : entries);

    /// <summary>
    /// Flips whether an entry's casing is enforced, storing the answer so the
    /// shape default never decides for it again.
    /// </summary>
    public void ToggleCasing(Guid id) => Mutate(entries => entries.Any(e => e.Id == id)
        ? [.. entries.Select(e => e.Id == id ? e with { EnforceCasing = !e.EnforcesCasing, CasingIsChosen = true } : e)]
        : entries);

    /// <summary>Flips an entry's star.</summary>
    public void ToggleStar(Guid id) => Mutate(entries => entries.Any(e => e.Id == id)
        ? [.. entries.Select(e => e.Id == id ? e with { Starred = !e.Starred } : e)]
        : entries);

    /// <summary>
    /// Adds a word learned from the user's edit. Returns null, and adds
    /// nothing, when the term or that wrong form is already known, or at the
    /// cap: the user's own entries always win over a guess.
    /// </summary>
    public DictionaryEntry? AddLearned(string term, string? wrongForm = null, bool? enforceCasing = null)
    {
        ArgumentNullException.ThrowIfNull(term);
        var trimmed = term.Trim();
        if (!IsValidLength(trimmed) || ContainsLineBreak(trimmed))
        {
            return null;
        }
        var rule = UsableMisspelling(wrongForm, trimmed);
        var entry = NewEntry(trimmed, rule, DictionarySource.Auto, enforceCasing);
        DictionaryEntry? added = null;
        Mutate(entries =>
        {
            added = null;
            if (entries.Any(e => SameTerm(e.Term, trimmed))
                || (rule is not null && IsClaimed(rule, entries))
                || entries.Count(e => e.Source == DictionarySource.Auto) >= MaxLearnedEntries)
            {
                return entries;
            }
            added = entry;
            return [.. entries, added];
        });
        return added;
    }

    // Check and revert in one document update, including on a concurrent retry.
    internal (bool Changed, bool Saved) UndoIfUnchanged(DictionaryEntry learned, bool casing, bool spelling, bool inheritedCasing = false)
    {
        var changed = false;
        var saved = Mutate(entries =>
        {
            changed = entries.Contains(learned) && (casing || spelling || learned.Source == DictionarySource.Auto);
            if (!changed)
            {
                return entries;
            }
            if (!casing && !spelling)
            {
                return [.. entries.Where(e => e.Id != learned.Id)];
            }
            var restored = casing ? learned with { EnforceCasing = inheritedCasing ? null : false } : learned;
            if (spelling)
            {
                restored = restored with { Misspelling = null, MisspellingIsLearned = false };
            }
            return [.. entries.Select(e => e.Id == learned.Id ? restored : e)];
        });
        return (changed, saved);
    }

    /// <summary>Sets whether an entry's casing is enforced, storing the answer explicitly.</summary>
    public void SetCasing(Guid id, bool enforced) => Mutate(entries => entries.Any(e => e.Id == id && e.EnforceCasing != enforced)
        ? [.. entries.Select(e => e.Id == id ? e with { EnforceCasing = enforced } : e)]
        : entries);

    /// <summary>Sets or clears an entry's "heard as" misspelling.</summary>
    public void SetMisspelling(Guid id, string? misspelling) => Mutate(entries =>
    {
        var match = entries.FirstOrDefault(e => e.Id == id);
        if (match is null)
        {
            return entries;
        }
        var clean = UsableMisspelling(misspelling, match.Term);
        if (string.Equals(match.Misspelling, clean, StringComparison.Ordinal))
        {
            return entries;
        }
        return [.. entries.Select(e => e.Id == id ? e with { Misspelling = clean, MisspellingIsLearned = false } : e)];
    });

    /// <summary>
    /// A casing fix the learner saw for a term the Dictionary already has,
    /// spelled exactly as the user fixed it: turns that entry's casing on.
    /// Returns it when this changed anything. <see cref="AddLearned"/> adds
    /// nothing for a term already here, so without this correcting "kubernetes"
    /// to the user's own "Kubernetes" taught nothing. An entry cased differently
    /// from the fix is left alone: the user's own spelling wins.
    /// </summary>
    public DictionaryEntry? EnforceLearnedCasing(string term) => LearnCasing(term).Entry;

    internal (DictionaryEntry? Entry, bool Inherited) LearnCasing(string term)
    {
        ArgumentNullException.ThrowIfNull(term);
        DictionaryEntry? changed = null;
        var inherited = false;
        Mutate(entries =>
        {
            changed = null;
            var match = ExactTerm(entries, term);
            if (match is null || match.EnforcesCasing)
            {
                return entries;
            }
            inherited = match.EnforceCasing is null;
            changed = match with { EnforceCasing = true };
            return [.. entries.Select(e => e.Id == match.Id ? changed : e)];
        });
        return (changed, inherited);
    }

    /// <summary>
    /// A spelling fix the learner saw for a term the Dictionary already has,
    /// spelled exactly as the user fixed it, when that entry has no "heard as"
    /// rule yet: attaches the rule and returns the updated entry. An existing
    /// misspelling, a differently cased entry, or a wrong form already mapped
    /// elsewhere is left alone: the user's own choices win.
    /// </summary>
    public DictionaryEntry? AddLearnedMisspelling(string term, string wrongForm)
    {
        ArgumentNullException.ThrowIfNull(term);
        ArgumentNullException.ThrowIfNull(wrongForm);
        var rule = UsableMisspelling(wrongForm, term);
        if (rule is null)
        {
            return null;
        }
        DictionaryEntry? changed = null;
        Mutate(entries =>
        {
            changed = null;
            var match = ExactTerm(entries, term);
            if (match is null
                || !string.IsNullOrEmpty(match.Misspelling)
                || IsClaimed(rule, entries))
            {
                return entries;
            }
            changed = match with { Misspelling = rule, MisspellingIsLearned = true };
            return [.. entries.Select(e => e.Id == match.Id ? changed : e)];
        });
        return changed;
    }

    /// <summary>
    /// Undo for a learned word. Returns the removed entry so the caller can
    /// tell the learner never to learn it again (or the next identical edit
    /// brings it straight back); null, removing nothing, for any entry that was
    /// not learned.
    /// </summary>
    public DictionaryEntry? RemoveLearned(Guid id)
    {
        DictionaryEntry? removed = null;
        Mutate(entries =>
        {
            removed = entries.FirstOrDefault(e => e.Id == id && e.Source == DictionarySource.Auto);
            return removed is null ? entries : [.. entries.Where(e => e.Id != id)];
        });
        return removed;
    }

    // MARK: - Pipeline inputs

    /// <summary>Vocabulary for the cleanup prompt: starred, then the user's own, then learned. At most 100.</summary>
    public IReadOnlyList<string> Vocabulary() => Prioritized().Take(MaxVocabularyTerms).Select(e => e.Term).ToList();

    /// <inheritdoc/>
    IReadOnlyList<string> IDictionarySource.SanitizedVocabulary(IReadOnlyList<string> extra) => SanitizedVocabulary(extra);

    /// <inheritdoc/>
    public IReadOnlyList<string> GeminiVocabulary(IReadOnlyList<string> extra) =>
        // Gemini transcribe guide, 2026-12-30. Match Swift's byte allowance for JSON escaping.
        BudgetedVocabulary(extra, maxBytes: 8_192, maxTerms: 1_000);

    /// <summary>The most screen hints reserved within the provider's term budget.</summary>
    private const int MaxScreenHintReserve = 30;

    /// <summary>
    /// Vocabulary as it goes over the wire: the shared sanitizer for both the
    /// cleanup prompt and the transcription request's custom vocabulary.
    /// Entries are user and CSV data, so line breaks are stripped and each term
    /// capped (a crafted entry must not smuggle its own instruction line into
    /// the prompt), and a total byte ceiling bounds the request. Only correct
    /// terms, never misspellings: biasing a recogniser toward "cooper netties"
    /// is actively harmful. <paramref name="extra"/> (screen hints) follows the
    /// Dictionary, reserving up to 30 slots inside <see cref="MaxVocabularyTerms"/>
    /// without evicting starred entries so engines capping at 100 do not drop
    /// every screen hint.
    /// </summary>
    public IReadOnlyList<string> SanitizedVocabulary(IEnumerable<string>? extra = null, int maxBytes = DefaultVocabularyBytes) =>
        BudgetedVocabulary(extra, maxBytes, MaxVocabularyTerms);

    private List<string> BudgetedVocabulary(IEnumerable<string>? extra, int maxBytes, int maxTerms)
    {
        static string Sanitize(string term) =>
            TextElements.Prefix(term.Replace('\n', ' ').Replace('\r', ' '), MaxTermLength).Trim();

        var ranked = Prioritized().Take(maxTerms).ToList();
        var ownTerms = new List<string>(ranked.Count);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var ownStarred = 0;
        foreach (var entry in ranked)
        {
            var clean = Sanitize(entry.Term);
            if (clean.Length == 0 || !seen.Add(TextElements.Folded(clean)))
            {
                continue;
            }
            ownTerms.Add(clean);
            if (entry.Starred)
            {
                ownStarred++;
            }
        }
        var extraTerms = new List<string>();
        foreach (var term in extra ?? [])
        {
            var clean = Sanitize(term);
            if (clean.Length == 0 || !seen.Add(TextElements.Folded(clean)))
            {
                continue;
            }
            extraTerms.Add(clean);
        }

        IEnumerable<string> combined;
        if (ownTerms.Count + extraTerms.Count <= maxTerms)
        {
            combined = ownTerms.Concat(extraTerms);
        }
        else
        {
            var reserve = Math.Min(extraTerms.Count, Math.Min(MaxScreenHintReserve, Math.Max(0, maxTerms - ownStarred)));
            var ownBudget = maxTerms - reserve;
            combined = ownTerms.Take(ownBudget).Concat(extraTerms.Take(reserve));
        }

        var used = 0;
        var output = new List<string>();
        foreach (var clean in combined)
        {
            var cost = Encoding.UTF8.GetByteCount(clean) + 1;
            if (used + cost > maxBytes)
            {
                break; // truncate from the end, so starred terms survive
            }
            used += cost;
            output.Add(clean);
        }
        return output;
    }

    /// <summary>
    /// Spelling hints for the prompt: the top 10 entries with misspellings,
    /// starred first, matching <see cref="Vocabulary"/>.
    /// </summary>
    public IReadOnlyList<ReplacementRule> Spellings() => SpellingRules(Prioritized().ToList()).Take(MaxSpellings).ToList();

    /// <summary>
    /// Each entry's wrong→right rule, in the order given. A learned rule whose
    /// wrong form is one of the user's own terms or wrong forms, wherever it
    /// ranks, or a term ranked above it is left out: a guess never overrules
    /// the user, and starring the guess does not make it theirs.
    /// </summary>
    private static IEnumerable<ReplacementRule> SpellingRules(List<DictionaryEntry> ranked)
    {
        var claimedByUser = ranked.Where(e => e.Source != DictionarySource.Auto).Select(e => e.Term)
            .Concat(ranked.Where(e => !e.HasLearnedMisspelling).Select(e => e.Misspelling).OfType<string>())
            .Select(TextElements.Folded).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var termsAbove = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var entry in ranked)
        {
            if (entry.Misspelling is { Length: > 0 } wrong)
            {
                var key = TextElements.Folded(wrong);
                if (!entry.HasLearnedMisspelling || !(claimedByUser.Contains(key) || termsAbove.Contains(key)))
                {
                    yield return new ReplacementRule(wrong, entry.Term);
                }
            }
            termsAbove.Add(TextElements.Folded(entry.Term));
        }
    }

    /// <summary>
    /// Every rule the replacement engine applies after the model: each entry's
    /// explicit wrong→right rule, then a casing rule (the term, in any case, →
    /// the term) for each entry that enforces casing, both in priority order.
    /// The bias a service gets before the model is only a bias; this is what makes
    /// a term come out the same whichever service heard it.
    /// </summary>
    public IReadOnlyList<ReplacementRule> ReplacementRules()
    {
        var ranked = Prioritized().ToList();
        return
        [
            .. SpellingRules(ranked),
            .. ranked.Where(e => e.EnforcesCasing).Select(e => new ReplacementRule(e.Term, e.Term)),
        ];
    }

    // MARK: - CSV (data portability)

    private const string LegacyHeader = "term,misspelling,casing,starred,learned,casing_chosen";
    private const string BackupHeader = LegacyHeader + ",term_learned";

    /// <summary>
    /// Write effective casing because a blank cell asks for today's default.
    /// A learned wrong form can belong to a user term, so term ownership
    /// needs its own flag.
    /// </summary>
    public string ExportCsv()
    {
        var lines = new List<string> { BackupHeader };
        foreach (var entry in Entries)
        {
            var casing = entry.EnforcesCasing ? "on" : "off";
            lines.Add($"\"{Quote(entry.Term)}\",\"{Quote(entry.Misspelling ?? "")}\",{casing},{On(entry.Starred)},{On(entry.HasLearnedMisspelling)},{On(entry.CasingIsChosen)},{On(entry.Source == DictionarySource.Auto)}");
        }
        return string.Join('\n', lines);

        static string On(bool value) => value ? "on" : "";
        static string Quote(string value) => value.Replace("\"", "\"\"", StringComparison.Ordinal);
    }

    /// <summary>
    /// Reads a Dictionary file's text, or null when the encoding is unknown, as
    /// the macOS <c>DictionaryStore.decodeCSV</c>. Excel writes "CSV UTF-8", the
    /// old Windows code page, or UTF-16 ("Unicode Text"). The code page accepts
    /// almost any bytes, so UTF-16 has to be recognised first, or it comes out
    /// as words full of NULs.
    /// </summary>
    public static string? DecodeCsv(ReadOnlySpan<byte> data)
    {
        string text;
        if (data.StartsWith(Encoding.Unicode.Preamble))
        {
            text = Encoding.Unicode.GetString(data[2..]);
        }
        else if (data.StartsWith(Encoding.BigEndianUnicode.Preamble))
        {
            text = Encoding.BigEndianUnicode.GetString(data[2..]);
        }
        else if (Utf8.IsValid(data))
        {
            text = Encoding.UTF8.GetString(data);
        }
        else
        {
            // Excel's legacy CSV. .NET CodePagesEncodingProvider, checked 2026-12-30.
            Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
            text = Encoding.GetEncoding(1252).GetString(data);
        }
        return text.Contains('\0', StringComparison.Ordinal) ? null : text;
    }

    /// <summary>
    /// Imports the columns <see cref="ExportCsv"/> writes, all but the term optional, skipping duplicates
    /// (against the Dictionary and the file itself), empty and over-long terms, and a
    /// header row. Adds at most <see cref="MaxImportedEntries"/>. A file whose first row
    /// has a tab outside quotes (Excel's "Unicode Text") is read as tab-separated.
    /// </summary>
    /// <returns>How many entries were added, and how many were left out by the limit.</returns>
    public DictionaryImportResult ImportCsv(string csv)
    {
        ArgumentNullException.ThrowIfNull(csv);
        // Strip a leading UTF-8 BOM (Excel and Sheets prepend one), so a header
        // row isn't imported as "\uFEFFterm" and the first term stays clean.
        var stripped = csv.StartsWith('\uFEFF') ? csv[1..] : csv;
        var records = SplitRecords(stripped);
        var separator = records.Count > 0 && ParseCsvLine(records[0], '\t').Count > 1 ? '\t' : ',';
        // Only drop the first line when its first cell is exactly a header
        // word: a prefix test would eat a real first entry like "terminal".
        var hasOwnership = false;
        var isBackup = false;
        if (records.Count > 0)
        {
            var header = ParseCsvLine(records[0], separator);
            if (HeaderWords.Contains(TextElements.Lowercased(header[0])))
            {
                records.RemoveAt(0);
                var names = TextElements.Lowercased(string.Join(',', header));
                hasOwnership = header.Count == 7 && names.Equals(BackupHeader, StringComparison.Ordinal);
                isBackup = hasOwnership || (header.Count == 6 && names.Equals(LegacyHeader, StringComparison.Ordinal));
            }
        }
        var imported = 0;
        var leftOut = 0;
        // A replay can skip a different set of rows. Keep IDs by source
        // term so edits to a later row still address that same entry.
        var candidates = new Dictionary<string, DictionaryEntry>(StringComparer.Ordinal);
        var saved = Mutate(entries =>
        {
            imported = 0;
            leftOut = 0;
            var current = entries.ToList();
            // Check both folds in backups: σ and ς share uppercase, K and K
            // share lowercase. Ordinary files keep the native comparison.
            var ordinary = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var backup = new HashSet<(string Lower, string Upper)>();
            bool Remember(string term) => isBackup
                ? backup.Add((TextElements.Lowercased(term), term.ToUpperInvariant()))
                : ordinary.Add(TextElements.Folded(term));
            foreach (var entry in current)
            {
                Remember(entry.Term);
            }
            foreach (var record in records)
            {
                var columns = ParseCsvLine(record, separator);
                var term = columns[0].Trim();
                if (!IsValidLength(term) || !Remember(term))
                {
                    continue;
                }
                if (imported >= MaxImportedEntries)
                {
                    leftOut++;
                    continue;
                }
                if (!candidates.TryGetValue(term, out var candidate))
                {
                    var misspelling = columns.Count > 1 ? UsableMisspelling(columns[1], term) : null;
                    var casing = (columns.Count > 2 ? ParseSwitch(columns[2]) : null) ?? DictionaryEntry.DefaultEnforcesCasing(term);
                    bool IsOn(int column) => columns.Count > column && ParseSwitch(columns[column]) == true;
                    var source = hasOwnership && IsOn(6) ? DictionarySource.Auto : DictionarySource.Csv;
                    candidate = NewEntry(term, misspelling, source, casing) with
                    {
                        Starred = IsOn(3),
                        MisspellingIsLearned = misspelling is not null && IsOn(4),
                        CasingIsChosen = IsOn(5),
                    };
                    candidates.Add(term, candidate);
                }
                current.Add(candidate);
                imported++;
            }
            return imported > 0 ? current : entries;
        });
        return new DictionaryImportResult(imported, leftOut, saved);
    }

    /// <inheritdoc />
    public void Dispose() => _file.Dispose();

    // MARK: - Helpers

    /// <summary>
    /// The order every capped pipeline input is cut in: starred, then the words
    /// the user typed or imported, then learned ones; newest first within each.
    /// Learned words are always the newest and can outnumber the 100-term
    /// request, so by date alone they pushed the user's own words out of it.
    /// </summary>
    public IEnumerable<DictionaryEntry> Prioritized() => Entries
        .OrderByDescending(e => e.Starred)
        .ThenBy(e => e.Source == DictionarySource.Auto)
        .ThenByDescending(e => e.CreatedAt);

    private DictionaryEntry NewEntry(string term, string? misspelling, DictionarySource source, bool? enforceCasing = null) =>
        new(Guid.NewGuid(), term, misspelling, Starred: false, _time.GetUtcNow(), source, enforceCasing);

    private bool Mutate(Func<IReadOnlyList<DictionaryEntry>, IReadOnlyList<DictionaryEntry>> change)
    {
        var result = _file.Commit(document =>
        {
            var entries = change(document.Entries);
            return ReferenceEquals(entries, document.Entries) ? document : document with { Entries = entries };
        });
        if (ReferenceEquals(result.Before, result.After))
        {
            // Retrying a failed import or Undo can be a no-op in memory.
            return result.Saved || TrySave();
        }
        Changed?.Invoke(this, EventArgs.Empty);
        return result.Saved;
    }

    private static bool? ParseSwitch(string cell) => TextElements.Lowercased(cell) switch
    {
        "on" or "true" => true,
        "off" or "false" => false,
        _ => null,
    };

    private static bool IsValidLength(string term) => TextElements.Length(term) is >= 1 and <= MaxTermLength;

    /// <summary>
    /// Whether a wrong form already means something here: it maps to another
    /// term, or it is itself a term the Dictionary spells ("openai" next to
    /// "OpenAI"), which a learned rule would rewrite.
    /// </summary>
    private static bool IsClaimed(string wrongForm, IReadOnlyList<DictionaryEntry> entries) =>
        entries.Any(e => SameTerm(e.Term, wrongForm) || (e.Misspelling is { } m && SameTerm(m, wrongForm)));

    private static bool SameTerm(string a, string b) =>
        string.Equals(TextElements.Folded(a), TextElements.Folded(b), StringComparison.OrdinalIgnoreCase);

    // A backup may contain both spellings. Prefer the exact stored alias.
    private static DictionaryEntry? ExactTerm(IReadOnlyList<DictionaryEntry> entries, string term) =>
        entries.FirstOrDefault(e => string.Equals(e.Term, term, StringComparison.Ordinal))
        ?? entries.FirstOrDefault(e => string.Equals(e.Term.Normalize(), term.Normalize(), StringComparison.Ordinal));

    /// <summary>
    /// A "heard as" form worth keeping as a rule: within the term limit,
    /// single-line, and not the term itself, which would only rewrite text for
    /// nothing. As the macOS <c>DictionaryStore.usableMisspelling</c>.
    /// </summary>
    private static string? UsableMisspelling(string? misspelling, string term)
    {
        var trimmed = misspelling?.Trim();
        return trimmed is not null && IsValidLength(trimmed) && !ContainsLineBreak(trimmed) && !SameTerm(trimmed, term) ? trimmed : null;
    }

    private static bool ContainsLineBreak(string text) => text.AsSpan().ContainsAny(TextElements.LineBreaks);

    /// <summary>
    /// Quote-aware record splitter: CRLF endings and RFC 4180 quoted newlines
    /// both break a naive line split (rows dropped or mangled while reporting success).
    /// </summary>
    private static List<string> SplitRecords(string csv)
    {
        var records = new List<string>();
        var current = new StringBuilder();
        var inQuotes = false;
        foreach (var c in csv)
        {
            if (c == '"')
            {
                inQuotes = !inQuotes;
                current.Append(c);
            }
            else if (!inQuotes && c is '\n' or '\r')
            {
                if (current.Length > 0)
                {
                    records.Add(current.ToString());
                }
                current.Clear();
            }
            else
            {
                current.Append(c);
            }
        }
        if (current.Length > 0)
        {
            records.Add(current.ToString());
        }
        return records;
    }

    private static List<string> ParseCsvLine(string line, char separator)
    {
        var columns = new List<string>();
        var current = new StringBuilder();
        var inQuotes = false;
        for (var i = 0; i < line.Length; i++)
        {
            var c = line[i];
            if (c == '"' && inQuotes && i + 1 < line.Length && line[i + 1] == '"')
            {
                current.Append('"'); // RFC 4180 escaped quote
                i++;
            }
            else if (c == '"')
            {
                inQuotes = !inQuotes;
            }
            else if (c == separator && !inQuotes)
            {
                columns.Add(current.ToString());
                current.Clear();
            }
            else
            {
                current.Append(c);
            }
        }
        columns.Add(current.ToString());
        return columns.Select(TextElements.TrimSpaces).ToList();
    }
}
