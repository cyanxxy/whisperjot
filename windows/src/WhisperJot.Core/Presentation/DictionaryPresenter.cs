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

using WhisperJot.Core.Settings;
using WhisperJot.Core.Text;

namespace WhisperJot.Core.Presentation;

/// <summary>What the Dictionary window says, with the macOS app's copy.</summary>
public static class DictionaryPresenter
{
    /// <summary>The word count, and the caps once they start to matter.</summary>
    public static string Summary(IReadOnlyList<DictionaryEntry> entries)
    {
        ArgumentNullException.ThrowIfNull(entries);
        var parts = new List<string> { entries.Count == 1 ? "1 word" : $"{entries.Count} words" };
        if (entries.Count > DictionaryStore.MaxVocabularyTerms)
        {
            parts.Add($"top {DictionaryStore.MaxVocabularyTerms} bias recognition");
        }
        if (Learned(entries) is var learned && learned >= DictionaryStore.MaxLearnedEntries)
        {
            parts.Add($"learned words full ({learned}/{DictionaryStore.MaxLearnedEntries})");
        }
        return string.Join(" · ", parts);
    }

    /// <summary>What the caps in <see cref="Summary"/> mean, or null while none applies.</summary>
    public static string? Help(IReadOnlyList<DictionaryEntry> entries)
    {
        ArgumentNullException.ThrowIfNull(entries);
        if (entries.Count > DictionaryStore.MaxVocabularyTerms)
        {
            return $"Only the first {DictionaryStore.MaxVocabularyTerms} words (starred, then added by you, then learned) are sent to guide recognition. "
                + "\"Heard as\" spellings and enforced casing apply to every dictation.";
        }
        return Learned(entries) >= DictionaryStore.MaxLearnedEntries
            ? $"Learning from your fixes stops at {DictionaryStore.MaxLearnedEntries} learned words. Remove or edit learned entries to free room."
            : null;
    }

    /// <summary>Why the store refused <paramref name="term"/>, for a word being added or edited.</summary>
    public static string Refused(string term)
    {
        ArgumentNullException.ThrowIfNull(term);
        return TextElements.Length(term.Trim()) switch
        {
            0 => "Type a word or phrase first",
            > DictionaryStore.MaxTermLength => $"Terms can be at most {DictionaryStore.MaxTermLength} characters",
            _ => "Already in your Dictionary",
        };
    }

    /// <summary>
    /// What was saved. A "heard as" form the store could not use (too long,
    /// several lines, or the word itself) is dropped, and silence would read as
    /// a rule that is there.
    /// </summary>
    /// <param name="verb">"Added" or "Saved".</param>
    /// <param name="saved">The entry as stored.</param>
    /// <param name="typedHeardAs">The "heard as" form as typed.</param>
    public static string Stored(string verb, DictionaryEntry saved, string typedHeardAs)
    {
        ArgumentNullException.ThrowIfNull(saved);
        ArgumentNullException.ThrowIfNull(typedHeardAs);
        return saved.Misspelling is null && typedHeardAs.Trim().Length > 0
            ? $"{verb} \"{saved.Term}\" — ignored invalid \"heard as\" spelling"
            : $"{verb} \"{saved.Term}\"";
    }

    /// <summary>The name a CSV export suggests, without its extension.</summary>
    /// <param name="storageFolderName">The build's data folder name, from its identity.</param>
    public static string ExportFileName(string storageFolderName)
    {
        ArgumentNullException.ThrowIfNull(storageFolderName);
        return $"{TextElements.Lowercased(storageFolderName).Replace(' ', '-')}-dictionary";
    }

    private static int Learned(IReadOnlyList<DictionaryEntry> entries) =>
        entries.Count(e => e.Source == DictionarySource.Auto);
}
