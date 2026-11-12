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
using System.Text;
using System.Text.Json.Serialization;
using WhisperJot.Core.Text;

namespace WhisperJot.Core.Learning;

/// <summary>What kind of fix a <see cref="LearnedCorrection"/> is.</summary>
public enum LearnedCorrectionKind
{
    /// <summary>Same letters, different case ("kubernetes" → "Kubernetes").</summary>
    Casing,
    /// <summary>Different letters ("Amar" → "Ammaar", "git hub" → "GitHub").</summary>
    Spelling,
}

/// <summary>One word the user fixed after it was inserted.</summary>
/// <param name="Wrong">What was inserted. Space-joined when several words became one.</param>
/// <param name="Right">What the user changed it to: the Dictionary term.</param>
/// <param name="Kind">Casing or spelling.</param>
public sealed record LearnedCorrection(
    string Wrong,
    string Right,
    [property: JsonConverter(typeof(LearnedCorrectionKindJsonConverter))] LearnedCorrectionKind Kind)
{
    /// <summary>
    /// Evidence identity. The wrong form is case-folded because the model's
    /// casing of its own mistake drifts between dictations; the right form is
    /// not, because its casing is the thing being learned.
    /// </summary>
    internal string EvidenceKey => $"{LearnedCorrectionKindIds.StableId(Kind)}|{TextElements.Lowercased(Wrong)}|{Right}";
}

/// <summary>
/// Pure diff of "what was inserted" against "what the user made of it", and
/// the repeated-evidence rule on top: the port of the macOS <c>EditLearner</c>,
/// pinned by shared/vectors/learning.json. No storage, no clock.
///
/// The bias is hard toward learning nothing. A missed word costs the user one
/// manual Dictionary entry; a wrong one silently rewrites their future
/// dictations. So every ambiguity resolves to "no correction".
/// </summary>
public sealed class EditLearner
{
    /// <summary>Longer dictations are skipped: a long take is mostly prose the user restructures rather than spells.</summary>
    public const int MaxInsertedUtf16 = 2_000;

    /// <summary>Per-check ceiling: a burst of "corrections" is a rewrite, not spelling.</summary>
    public const int MaxCorrectionsPerCheck = 3;

    private static readonly FrozenSet<char> InnerConnectors = FrozenSet.Create('\'', '’', '-', '_', '.');

    private readonly Func<string, bool> _lexicon;

    /// <summary>
    /// <paramref name="isOrdinaryWord"/> is the system lexicon: it receives a
    /// lowercased word and answers true for an ordinary word that never belongs
    /// in the Dictionary. Without one, only <see cref="Stopwords"/> count.
    /// </summary>
    public EditLearner(Func<string, bool>? isOrdinaryWord = null)
    {
        _lexicon = isOrdinaryWord ?? (static _ => false);
        HasLexicon = isOrdinaryWord is not null;
    }

    /// <summary>Whether a system lexicon answers <see cref="IsOrdinary"/>, or only the stopwords do.</summary>
    public bool HasLexicon { get; }

    /// <summary>
    /// Whether <paramref name="word"/> is spelled like an everyday word: all
    /// lowercase letters (an apostrophe allowed). Without a lexicon this is the
    /// best available guess that "affect" is a word and "Mansur" a name.
    /// </summary>
    public static bool LooksOrdinary(string word)
    {
        ArgumentNullException.ThrowIfNull(word);
        return word.Length > 0
            && word.All(c => c is '\'' or '’' || (char.IsLetter(c) && !char.IsUpper(c)));
    }

    /// <summary>
    /// True for stopwords and anything the lexicon knows in lowercase. A word
    /// the lexicon only accepts capitalised is a proper noun or brand: exactly
    /// the Dictionary's business.
    /// </summary>
    public bool IsOrdinary(string word)
    {
        ArgumentNullException.ThrowIfNull(word);
        var folded = TextElements.Lowercased(word);
        return Stopwords.Contains(folded) || _lexicon(folded);
    }

    // MARK: - Diff

    /// <summary>Corrections between what was inserted and what the text holds now.</summary>
    /// <param name="inserted">The exact string that was inserted.</param>
    /// <param name="contextBefore">The text that sat immediately before it at insertion time.</param>
    /// <param name="window">The text as read now, starting at the same offset as <paramref name="contextBefore"/> did.</param>
    /// <param name="windowIsClipped">The read stopped before the end of the text, so the final word may be a fragment.</param>
    public IReadOnlyList<LearnedCorrection> Corrections(string inserted, string contextBefore, string window, bool windowIsClipped)
    {
        ArgumentNullException.ThrowIfNull(inserted);
        ArgumentNullException.ThrowIfNull(contextBefore);
        ArgumentNullException.ThrowIfNull(window);
        if (inserted.Length == 0 || inserted.Length > MaxInsertedUtf16)
        {
            return [];
        }
        // The context before the dictation must be untouched, in UTF-16 units
        // (as macOS compares it). If it moved, every position below is a guess.
        if (!window.StartsWith(contextBefore, StringComparison.Ordinal))
        {
            return [];
        }
        var body = window[contextBefore.Length..];

        var before = Words(inserted);
        var after = Words(body);
        if (windowIsClipped && after.Count > 0 && after[^1].EndsAtTextEnd)
        {
            after.RemoveAt(after.Count - 1); // "Kubern…" is the window edge, not an edit
        }
        if (before.Count == 0 || after.Count == 0)
        {
            return [];
        }

        var beforeText = before.ConvertAll(w => w.Text);
        var afterText = after.ConvertAll(w => w.Text);
        var anchors = LongestCommonSubsequence(beforeText, afterText);
        // A long dictation that mostly no longer matches was rewritten, not corrected.
        if (before.Count >= 3 && anchors.Count * 2 < before.Count)
        {
            return [];
        }

        var found = new List<LearnedCorrection>();
        var lastBefore = 0;
        var lastAfter = 0;
        foreach (var (beforeIndex, afterIndex) in anchors)
        {
            found.AddRange(Pair(beforeText[lastBefore..beforeIndex], afterText[lastAfter..afterIndex], rightAnchored: true));
            lastBefore = beforeIndex + 1;
            lastAfter = afterIndex + 1;
        }
        found.AddRange(Pair(beforeText[lastBefore..], afterText[lastAfter..], rightAnchored: false));

        var unique = found.Distinct().ToList();
        return unique.Count > MaxCorrectionsPerCheck ? [] : unique;
    }

    /// <summary>One gap: the inserted words <paramref name="wrong"/> were replaced by the observed <paramref name="right"/>.</summary>
    private List<LearnedCorrection> Pair(List<string> wrong, List<string> right, bool rightAnchored)
    {
        if (wrong.Count == 0 || right.Count == 0)
        {
            return [];
        }
        if (rightAnchored)
        {
            if (wrong.Count == right.Count && wrong.Count <= MaxCorrectionsPerCheck)
            {
                return Classify(wrong, right);
            }
            if (right.Count == 1 && wrong.Count is >= 2 and <= 3)
            {
                return Merge(wrong, right[0], anchoredBothSides: true) is { } joined ? [joined] : [];
            }
            return []; // a different number of words on each side is rephrasing
        }
        // The last gap also holds whatever trailing text the window caught,
        // so only its START lines up with the inserted words.
        if (wrong.Count is >= 2 and <= 3 && Merge(wrong, right[0], anchoredBothSides: false) is { } merged)
        {
            return [merged];
        }
        if (wrong.Count > MaxCorrectionsPerCheck || right.Count < wrong.Count)
        {
            return [];
        }
        return Classify(wrong, right);
    }

    private List<LearnedCorrection> Classify(List<string> wrong, List<string> right)
    {
        var output = new List<LearnedCorrection>();
        for (var i = 0; i < wrong.Count; i++)
        {
            if (Classify(wrong[i], right[i]) is { } correction)
            {
                output.Add(correction);
            }
        }
        return output;
    }

    /// <summary>Word → word.</summary>
    private LearnedCorrection? Classify(string wrong, string right)
    {
        if (string.Equals(wrong, right, StringComparison.Ordinal) || !IsLearnableTerm(right))
        {
            return null;
        }
        var foldedWrong = TextElements.Lowercased(wrong);
        var foldedRight = TextElements.Lowercased(right);
        if (string.Equals(foldedWrong, foldedRight, StringComparison.Ordinal))
        {
            return new LearnedCorrection(wrong, right, LearnedCorrectionKind.Casing);
        }
        // Never more than half the word: three edits turn "cat" into "dog",
        // which is a different word, not a misspelling.
        return EditDistance(foldedWrong, foldedRight) <= SpellingBudget(right)
            ? new LearnedCorrection(wrong, right, LearnedCorrectionKind.Spelling)
            : null;
    }

    /// <summary>
    /// Several words → one ("git hub" → "GitHub", "cooper netties" → "Kubernetes").
    /// A phonetic mishearing is far past the spelling budget, so it is accepted
    /// only with unchanged words on both sides, and only within half the longer
    /// length, which still rejects unrelated swaps ("big red" → "Kubernetes").
    /// </summary>
    private LearnedCorrection? Merge(List<string> wrong, string right, bool anchoredBothSides)
    {
        if (!IsLearnableTerm(right))
        {
            return null;
        }
        var joined = TextElements.Lowercased(string.Concat(wrong));
        var distance = EditDistance(joined, TextElements.Lowercased(right));
        var close = distance <= SpellingBudget(right);
        var similar = anchoredBothSides && distance * 2 <= Math.Max(TextElements.Length(joined), TextElements.Length(right));
        return close || similar ? new LearnedCorrection(string.Join(' ', wrong), right, LearnedCorrectionKind.Spelling) : null;
    }

    private static int SpellingBudget(string right) => Math.Min(3, Math.Max(1, TextElements.Length(right) / 2));

    /// <summary>Length ≥ 3, has letters, not a number ("1045", "2FA", "3pm"), not ordinary.</summary>
    private bool IsLearnableTerm(string word)
    {
        var elements = TextElements.Split(word);
        if (elements.Count < 3 || IsNumber(elements[0]) || !elements.Any(IsLetter))
        {
            return false;
        }
        return !IsOrdinary(word);
    }

    // MARK: - Evidence

    /// <summary>
    /// Folds this check's corrections into the evidence and returns the ones
    /// that crossed their threshold: one sighting for a casing fix, two for a
    /// spelling swap (one could be the user rephrasing; twice is a pattern).
    /// </summary>
    public static IReadOnlyList<LearnedCorrection> Accumulate(
        IEnumerable<LearnedCorrection> corrections, LearningEvidence evidence, DateTimeOffset now)
    {
        ArgumentNullException.ThrowIfNull(corrections);
        ArgumentNullException.ThrowIfNull(evidence);
        evidence.Expire(now);
        var learned = new List<LearnedCorrection>();
        foreach (var correction in corrections.Where(c => !evidence.IsDeclined(c.Right)))
        {
            var count = evidence.Bump(correction, now);
            var threshold = correction.Kind == LearnedCorrectionKind.Casing ? 1 : 2;
            if (count >= threshold)
            {
                evidence.Clear(correction);
                learned.Add(correction);
            }
        }
        evidence.Cap();
        return learned;
    }

    /// <summary>
    /// A fix the user made in History, on a transcript they opened to correct.
    /// That is deliberate, so one sighting is enough. An undone term stays undone.
    /// </summary>
    public static IReadOnlyList<LearnedCorrection> AcceptExplicit(IEnumerable<LearnedCorrection> corrections, LearningEvidence evidence)
    {
        ArgumentNullException.ThrowIfNull(corrections);
        ArgumentNullException.ThrowIfNull(evidence);
        var accepted = corrections.Where(c => !evidence.IsDeclined(c.Right)).ToList();
        accepted.ForEach(evidence.Clear);
        return accepted;
    }

    // MARK: - Tokens

    internal readonly record struct Word(string Text, bool EndsAtTextEnd);

    /// <summary>
    /// Words with their outer punctuation stripped. Inner connectors stay when
    /// they sit between word characters, so "don't", "e-mail", "Node.js" and
    /// "snake_case" are one word, while "end." and "(gRPC)" lose the dressing.
    /// </summary>
    internal static List<Word> Words(string text)
    {
        var elements = TextElements.Split(text);
        var words = new List<Word>();
        var current = new StringBuilder();
        for (var i = 0; i < elements.Count; i++)
        {
            var element = elements[i];
            if (IsWordElement(element))
            {
                current.Append(element);
            }
            else if (element.Length == 1 && InnerConnectors.Contains(element[0]) && current.Length > 0
                && i + 1 < elements.Count && IsWordElement(elements[i + 1]))
            {
                current.Append(element);
            }
            else
            {
                Flush(atEnd: false);
            }
        }
        Flush(atEnd: true);
        return words;

        void Flush(bool atEnd)
        {
            if (current.Length > 0)
            {
                words.Add(new Word(current.ToString(), atEnd));
                current.Clear();
            }
        }
    }

    private static bool IsWordElement(string element) => IsLetter(element) || IsNumber(element);

    /// <summary>As Swift's <c>Character.isLetter</c>: judged by the cluster's first scalar.</summary>
    private static bool IsLetter(string element) =>
        element.Length > 0 && (Rune.IsLetter(Rune.GetRuneAt(element, 0))
            || Rune.GetUnicodeCategory(Rune.GetRuneAt(element, 0)) == System.Globalization.UnicodeCategory.LetterNumber);

    /// <summary>As Swift's <c>Character.isNumber</c>: judged by the cluster's first scalar.</summary>
    private static bool IsNumber(string element) => element.Length > 0 && Rune.IsNumber(Rune.GetRuneAt(element, 0));

    /// <summary>Index pairs of the longest common subsequence, in order. Exact match: a casing fix must surface as a gap.</summary>
    internal static List<(int Before, int After)> LongestCommonSubsequence(List<string> lhs, List<string> rhs)
    {
        if (lhs.Count == 0 || rhs.Count == 0)
        {
            return [];
        }
        var width = rhs.Count + 1;
        var table = new int[(lhs.Count + 1) * width];
        for (var i = lhs.Count - 1; i >= 0; i--)
        {
            for (var j = rhs.Count - 1; j >= 0; j--)
            {
                table[(i * width) + j] = string.Equals(lhs[i], rhs[j], StringComparison.Ordinal)
                    ? table[((i + 1) * width) + j + 1] + 1
                    : Math.Max(table[((i + 1) * width) + j], table[(i * width) + j + 1]);
            }
        }
        var pairs = new List<(int, int)>();
        var a = 0;
        var b = 0;
        while (a < lhs.Count && b < rhs.Count)
        {
            if (string.Equals(lhs[a], rhs[b], StringComparison.Ordinal))
            {
                pairs.Add((a, b));
                a++;
                b++;
            }
            else if (table[((a + 1) * width) + b] >= table[(a * width) + b + 1])
            {
                a++;
            }
            else
            {
                b++;
            }
        }
        return pairs;
    }

    /// <summary>
    /// Optimal-string-alignment distance over user-perceived characters: insert,
    /// delete, substitute, and swap two neighbours each cost 1, so "Kubernetse"
    /// is one slip, not two.
    /// </summary>
    public static int EditDistance(string lhs, string rhs)
    {
        ArgumentNullException.ThrowIfNull(lhs);
        ArgumentNullException.ThrowIfNull(rhs);
        var a = TextElements.Split(lhs);
        var b = TextElements.Split(rhs);
        if (a.Count == 0)
        {
            return b.Count;
        }
        if (b.Count == 0)
        {
            return a.Count;
        }
        var previous2 = new int[b.Count + 1];
        var previous = Enumerable.Range(0, b.Count + 1).ToArray();
        var current = new int[b.Count + 1];
        for (var i = 1; i <= a.Count; i++)
        {
            current[0] = i;
            for (var j = 1; j <= b.Count; j++)
            {
                var cost = string.Equals(a[i - 1], b[j - 1], StringComparison.Ordinal) ? 0 : 1;
                current[j] = Math.Min(Math.Min(previous[j] + 1, current[j - 1] + 1), previous[j - 1] + cost);
                if (i > 1 && j > 1 && string.Equals(a[i - 1], b[j - 2], StringComparison.Ordinal)
                    && string.Equals(a[i - 2], b[j - 1], StringComparison.Ordinal))
                {
                    current[j] = Math.Min(current[j], previous2[j - 2] + 1);
                }
            }
            (previous2, previous, current) = (previous, current, previous2);
        }
        return previous[b.Count];
    }

    /// <summary>
    /// Words that are never a Dictionary term whatever the lexicon says: the
    /// lexicon is optional, this list is not. The same list as macOS.
    /// </summary>
    internal static readonly FrozenSet<string> Stopwords = FrozenSet.Create(StringComparer.Ordinal,
        "a", "about", "above", "after", "again", "against", "all", "also", "am", "an", "and", "any",
        "are", "as", "at", "be", "because", "been", "before", "being", "below", "between", "both",
        "but", "by", "can", "could", "did", "do", "does", "doing", "done", "down", "during", "each",
        "even", "few", "for", "from", "further", "get", "got", "had", "has", "have", "having", "he",
        "her", "here", "hers", "herself", "him", "himself", "his", "how", "i", "if", "in", "into",
        "is", "it", "its", "itself", "just", "let", "like", "made", "make", "many", "may", "me",
        "might", "more", "most", "much", "must", "my", "myself", "need", "new", "no", "nor", "not",
        "now", "of", "off", "ok", "okay", "on", "once", "one", "only", "or", "other", "our", "ours",
        "ourselves", "out", "over", "own", "please", "same", "say", "said", "see", "she", "should",
        "so", "some", "such", "than", "thank", "thanks", "that", "the", "their", "theirs", "them",
        "themselves", "then", "there", "these", "they", "thing", "things", "think", "this", "those",
        "through", "to", "too", "under", "until", "up", "us", "very", "want", "was", "way", "we",
        "well", "were", "what", "when", "where", "which", "while", "who", "whom", "why", "will",
        "with", "would", "yes", "yeah", "yet", "you", "your", "yours", "yourself", "yourselves",
        "don't", "can't", "won't", "isn't", "it's", "i'm", "i've", "i'll", "that's", "there's");
}
