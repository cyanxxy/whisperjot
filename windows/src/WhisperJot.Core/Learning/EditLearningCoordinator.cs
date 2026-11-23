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

using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Learning;

/// <summary>What one fix added to the Dictionary, usually a single word.</summary>
/// <param name="Entries">The entries added, or updated in place with casing or a misspelling.</param>
/// <param name="CasingTurnedOn">
/// Entries that were already in the Dictionary and only had their casing turned
/// on. Undo turns it off again rather than removing them.
/// </param>
/// <param name="MisspellingAdded">
/// Entries that were already in the Dictionary and only had a "heard as"
/// misspelling attached. Undo clears it again rather than removing them.
/// </param>
public sealed record LearnedWords(
    IReadOnlyList<DictionaryEntry> Entries,
    IReadOnlySet<Guid> CasingTurnedOn,
    IReadOnlySet<Guid> MisspellingAdded)
{
    /// <summary>The word the notice names.</summary>
    public string Headline => Entries.Count > 0 ? Entries[0].Term : "";

    /// <summary>
    /// This batch and <paramref name="other"/>, a later one, as one notice: a
    /// second fix must not take away the first one's Undo. An entry the first
    /// batch added stays an added one, whatever the second then did to it, so
    /// undoing removes it.
    /// </summary>
    public LearnedWords Merging(LearnedWords other)
    {
        ArgumentNullException.ThrowIfNull(other);
        var combined = Entries.ToList();
        foreach (var entry in other.Entries)
        {
            var index = combined.FindIndex(e => e.Id == entry.Id);
            if (index >= 0)
            {
                combined[index] = entry;
            }
            else
            {
                combined.Add(entry);
            }
        }
        var added = Added().Concat(other.Added()).ToHashSet();
        return new LearnedWords(
            combined,
            CasingTurnedOn.Union(other.CasingTurnedOn).Except(added).ToHashSet(),
            MisspellingAdded.Union(other.MisspellingAdded).Except(added).ToHashSet());
    }

    /// <summary>Whether <paramref name="entry"/> was the user's already and only updated in place.</summary>
    internal bool UpdatedInPlace(DictionaryEntry entry) =>
        CasingTurnedOn.Contains(entry.Id) || MisspellingAdded.Contains(entry.Id);

    private IEnumerable<Guid> Added() => Entries.Where(e => !UpdatedInPlace(e)).Select(e => e.Id);
}

/// <summary>
/// Turns the user's fixes into Dictionary words, and undoes them. The port of
/// the macOS <c>EditLearningCoordinator</c>'s History route; the macOS field
/// re-read after an insertion (Accessibility) has no Windows counterpart yet.
/// </summary>
public sealed class EditLearningCoordinator
{
    private readonly DictionaryStore _dictionary;
    private readonly LearningStore _evidence;
    private readonly EditLearner _learner;
    private readonly Func<bool> _isEnabled;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;

    /// <summary>Learns into <paramref name="dictionary"/> while <paramref name="isEnabled"/> says so.</summary>
    public EditLearningCoordinator(
        DictionaryStore dictionary,
        LearningStore evidence,
        Func<bool> isEnabled,
        EditLearner? learner = null,
        ILogger<EditLearningCoordinator>? logger = null,
        TimeProvider? time = null)
    {
        ArgumentNullException.ThrowIfNull(dictionary);
        ArgumentNullException.ThrowIfNull(evidence);
        ArgumentNullException.ThrowIfNull(isEnabled);
        _dictionary = dictionary;
        _evidence = evidence;
        _isEnabled = isEnabled;
        _learner = learner ?? new EditLearner();
        _time = time ?? TimeProvider.System;
        _logger = (ILogger?)logger ?? NullLogger.Instance;
    }

    /// <summary>
    /// The user corrected a transcript in History. The same diff and word
    /// filters as a field re-read apply; the two-sightings rule does not,
    /// because a fix made there is deliberate, except for a fix of an
    /// everyday-looking word when there is no lexicon (see <see cref="NeedsSecondSighting"/>).
    /// Null when nothing was learned.
    /// </summary>
    public LearnedWords? LearnFromFix(string original, string corrected)
    {
        ArgumentNullException.ThrowIfNull(original);
        ArgumentNullException.ThrowIfNull(corrected);
        if (!_isEnabled())
        {
            return null;
        }
        var found = _learner.Corrections(original, contextBefore: "", window: corrected, windowIsClipped: false, explicitFix: true);
        var deliberate = found.Where(c => !NeedsSecondSighting(c)).ToList();
        var everyday = found.Where(NeedsSecondSighting).ToList();
        var learned = Store([.. _evidence.RecordExplicit(deliberate), .. _evidence.Record(everyday, _time.GetUtcNow())]);
        _logger.HistoryFix(found.Count, learned.Entries.Count);
        return learned.Entries.Count == 0 ? null : learned;
    }

    /// <summary>
    /// A spelling fix of one everyday-looking word, with no lexicon to say
    /// whether it is a word. Stored, its rule rewrites the wrong form in every
    /// future dictation, so one "affect" → "effect" fix would change every
    /// "affect" from then on. It waits for the same fix a second time; a
    /// misspelled name ("Mansur") and a misheard phrase are learned at once.
    /// With a lexicon, <see cref="RuleForm"/> already keeps ordinary words
    /// from becoming rules.
    /// </summary>
    private bool NeedsSecondSighting(LearnedCorrection correction) =>
        !_learner.HasLexicon
        && correction.Kind == LearnedCorrectionKind.Spelling
        && !correction.Wrong.Contains(' ', StringComparison.Ordinal)
        && EditLearner.LooksOrdinary(correction.Wrong);

    /// <summary>
    /// Undo from the notice: removes the words (or, for a word that was already
    /// there, reverts the learned casing or misspelling) and never learns them again.
    /// </summary>
    public void Undo(LearnedWords learned)
    {
        ArgumentNullException.ThrowIfNull(learned);
        var handled = new HashSet<Guid>();
        foreach (var entry in learned.Entries)
        {
            if (!handled.Add(entry.Id))
            {
                continue;
            }
            var turnedOnCasing = learned.CasingTurnedOn.Contains(entry.Id);
            var addedMisspelling = learned.MisspellingAdded.Contains(entry.Id);
            if (turnedOnCasing || addedMisspelling)
            {
                if (turnedOnCasing)
                {
                    _dictionary.SetCasing(entry.Id, enforced: false);
                }
                if (addedMisspelling)
                {
                    _dictionary.SetMisspelling(entry.Id, misspelling: null);
                }
                _evidence.Decline(entry.Term);
            }
            else
            {
                Forget(entry.Id);
            }
        }
        _logger.Undid(learned.Entries.Count);
    }

    /// <summary>
    /// Removes a learned entry and keeps it from being learned again, or the
    /// next identical fix would bring it straight back. False for an entry the
    /// user typed or imported, which is not touched.
    /// </summary>
    public bool Forget(Guid id)
    {
        if (_dictionary.RemoveLearned(id) is not { } removed)
        {
            return false;
        }
        _evidence.Decline(removed.Term);
        return true;
    }

    /// <summary>
    /// Writes accepted corrections into the Dictionary: a new entry each, or,
    /// for a casing or spelling fix of a term already there, that entry's casing
    /// turned on or misspelling attached.
    /// </summary>
    private LearnedWords Store(IReadOnlyList<LearnedCorrection> corrections)
    {
        var entries = new List<DictionaryEntry>();
        var newlyAdded = new HashSet<Guid>();
        var casingTurnedOn = new HashSet<Guid>();
        var misspellingAdded = new HashSet<Guid>();

        void Record(DictionaryEntry entry)
        {
            var index = entries.FindIndex(e => e.Id == entry.Id);
            if (index >= 0)
            {
                entries[index] = entry;
            }
            else
            {
                entries.Add(entry);
            }
        }

        foreach (var correction in corrections)
        {
            var isCasing = correction.Kind == LearnedCorrectionKind.Casing;
            if (_dictionary.AddLearned(correction.Right, RuleForm(correction), isCasing ? true : null) is { } added)
            {
                newlyAdded.Add(added.Id);
                Record(added);
            }
            else if (isCasing && _dictionary.EnforceLearnedCasing(correction.Right) is { } existing)
            {
                Record(existing);
                if (!newlyAdded.Contains(existing.Id))
                {
                    casingTurnedOn.Add(existing.Id);
                }
            }
            else if (!isCasing && RuleForm(correction) is { } rule
                && _dictionary.AddLearnedMisspelling(correction.Right, rule) is { } withRule)
            {
                Record(withRule);
                if (!newlyAdded.Contains(withRule.Id))
                {
                    misspellingAdded.Add(withRule.Id);
                }
            }
        }
        return new LearnedWords(entries, casingTurnedOn, misspellingAdded);
    }

    /// <summary>
    /// The wrong→right rule to store, if any. A casing fix needs none. A single
    /// ORDINARY word is never made a rule either: the replacement engine
    /// enforces rules on every future dictation, and "clod" → "Claude" would
    /// rewrite every real clod. The term still lands as vocabulary.
    /// </summary>
    private string? RuleForm(LearnedCorrection correction)
    {
        if (correction.Kind != LearnedCorrectionKind.Spelling)
        {
            return null;
        }
        var singleWord = !correction.Wrong.Contains(' ', StringComparison.Ordinal);
        return singleWord && _learner.IsOrdinary(correction.Wrong) ? null : correction.Wrong;
    }
}

/// <summary>The Learning category's log lines. Counts only, never the words.</summary>
internal static partial class LearningLog
{
    [LoggerMessage(Level = LogLevel.Information, Message = "History fix: {Found} correction(s), learned {Learned}")]
    public static partial void HistoryFix(this ILogger logger, int found, int learned);

    [LoggerMessage(Level = LogLevel.Information, Message = "Undid {Count} learned word(s)")]
    public static partial void Undid(this ILogger logger, int count);
}
