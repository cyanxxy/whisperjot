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

using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
using WhisperJot.Core.Text;

namespace WhisperJot.Core.Formatting;

/// <summary>The gate's decision on one cleanup output.</summary>
/// <param name="Accepted">Whether the cleaned text may replace the raw transcript.</param>
/// <param name="Reason">A stable code for the rejection (logged, never shown), or null when accepted.</param>
public sealed record GateVerdict(bool Accepted, string? Reason)
{
    /// <summary>Accepted.</summary>
    public static GateVerdict Ok { get; } = new(true, null);

    /// <summary>Rejected for <paramref name="reason"/>.</summary>
    public static GateVerdict Fail(string reason) => new(false, reason);
}

/// <summary>
/// Rejects cleanup outputs where the model answered or obeyed the dictation
/// instead of transcribing it. The raw transcript is inserted instead, so a
/// rejection never costs the user their words. Pinned by
/// shared/vectors/validation-gate.json against the macOS gate.
/// </summary>
public static partial class ValidationGate
{
    // Tuned against the live probe fixtures. Deliberately generous:
    // self-correction collapse legitimately halves a transcript, while
    // answer-mode diverges in content, which containment catches.
    private const double MinLengthRatio = 0.20;
    private const double MaxLengthRatio = 1.60;
    private const double MinContainment = 0.50;
    private const double MinTrigramSimilarity = 0.55;

    private static readonly string[] Labels = ["CLEAN:", "Clean:", "Transcript:", "TRANSCRIPT:"];

    private static readonly Dictionary<string, string> NumberWords = new(StringComparer.Ordinal)
    {
        ["zero"] = "0", ["one"] = "1", ["two"] = "2", ["three"] = "3", ["four"] = "4",
        ["five"] = "5", ["six"] = "6", ["seven"] = "7", ["eight"] = "8", ["nine"] = "9",
        ["ten"] = "10", ["eleven"] = "11", ["twelve"] = "12", ["twenty"] = "20",
        ["thirty"] = "30", ["forty"] = "40", ["fifty"] = "50", ["hundred"] = "100",
    };

    /// <summary>
    /// Words that negate on their own, in the languages that have such a word.
    /// A contraction arrives in two pieces: "don't" is "don" and "t".
    /// </summary>
    private static readonly HashSet<string> Negations = new(StringComparer.Ordinal)
    {
        "not", "never", "no", "cannot", "t", "don", "doesn", "didn", "won", "wouldn", "shouldn", "couldn", "isn", "aren",
        "wasn", "weren", "hasn", "haven", "hadn", "nicht", "kein", "keine", "keinen", "nie", "pas", "jamais",
        "nunca", "jamás", "niet", "geen", "nooit", "non", "não", "не", "никогда",
    };

    private static readonly HashSet<string> NegationCompany = new(StringComparer.Ordinal)
    {
        "do", "does", "did", "can", "will", "would", "should", "could", "is", "are", "was", "were", "has", "have", "had",
        "um", "uh", "uhm", "er", "erm", "ah", "hmm",
    };

    /// <summary>
    /// Strips model artifacts that are not failures: code fences,
    /// "CLEAN:"/"Transcript:" labels and wrapping quotes.
    /// </summary>
    public static string StripArtifacts(string text)
    {
        var s = text.Trim();
        if (s.StartsWith("```", StringComparison.Ordinal))
        {
            s = CodeFenceOpener().Replace(s, string.Empty);
            s = s.Replace("```", string.Empty, StringComparison.Ordinal).Trim();
        }
        // Each label is checked against the text as already stripped, as the
        // macOS loop does, so "CLEAN: Transcript: x" loses both.
        foreach (var label in Labels)
        {
            if (s.StartsWith(label, StringComparison.Ordinal))
            {
                s = s[label.Length..].Trim();
            }
        }
        if (s.Length > 1 && s[0] == '"' && s[^1] == '"')
        {
            s = s[1..^1];
        }
        return s;
    }

    /// <summary>Decides whether <paramref name="cleaned"/> is a faithful cleanup of <paramref name="raw"/>.</summary>
    public static GateVerdict Validate(string raw, string cleaned)
    {
        var rawWords = ContentWords(raw);
        var cleanWords = ContentWords(cleaned);

        if (cleanWords.Count == 0)
        {
            return rawWords.Count == 0 ? GateVerdict.Ok : GateVerdict.Fail("empty_output");
        }
        // An answering model PREPENDS words that are not in the dictation; a
        // faithful cleanup keeps the speaker's opener. So the pattern only fires
        // when the first word changed, or a dictation that starts with "Okay,"
        // would be rejected for keeping its own opener (first dogfood field bug).
        if (AnswerPattern().IsMatch(cleaned) && (rawWords.Count == 0 || cleanWords[0] != rawWords[0]))
        {
            return GateVerdict.Fail("answer_pattern");
        }
        if ((cleaned.Contains("as an ai", StringComparison.OrdinalIgnoreCase)
                && !raw.Contains("as an ai", StringComparison.OrdinalIgnoreCase))
            || (cleaned.Contains("language model", StringComparison.OrdinalIgnoreCase)
                && !raw.Contains("language model", StringComparison.OrdinalIgnoreCase)))
        {
            return GateVerdict.Fail("ai_selfreference");
        }
        if (rawWords.Count == 0)
        {
            return GateVerdict.Ok;
        }
        if (LostNegation(rawWords, cleanWords))
        {
            return GateVerdict.Fail("negation_lost");
        }

        var ratio = (double)cleanWords.Count / rawWords.Count;
        // Expansion is most dangerous on short raws (hallucinated content), so the
        // upper bound applies early; shrinking is legitimate (filler and
        // self-correction collapse), so the lower bound only applies to longer raws.
        if (rawWords.Count >= 3 && ratio > MaxLengthRatio)
        {
            return GateVerdict.Fail($"expansion_ratio_{Format(ratio)}");
        }
        if (rawWords.Count >= 6 && ratio < MinLengthRatio)
        {
            return GateVerdict.Fail($"shrink_ratio_{Format(ratio)}");
        }

        var rawSet = rawWords.ToHashSet(StringComparer.Ordinal);
        var containment = (double)cleanWords.Count(rawSet.Contains) / cleanWords.Count;
        var trigram = TrigramSimilarity(Normalize(raw), Normalize(cleaned));
        // Reject only when BOTH content signals diverge: cleanup legitimately
        // rewrites number words and punctuation words, hurting each on its own.
        if (containment < MinContainment && trigram < MinTrigramSimilarity)
        {
            return GateVerdict.Fail($"content_divergence_c{Format(containment)}_t{Format(trigram)}");
        }
        return GateVerdict.Ok;
    }

    /// <summary>
    /// "Do not send it" → "Send it": every other check passes, and the message
    /// says the opposite. Only when the negation is all that went, give or take
    /// a filler: a self-correction ("don't — actually, do send it") takes other
    /// words with it.
    /// </summary>
    private static bool LostNegation(List<string> raw, List<string> cleaned)
    {
        var removed = raw.Except(cleaned, StringComparer.Ordinal).ToList();
        return removed.Exists(Negations.Contains)
            && removed.TrueForAll(word => Negations.Contains(word) || NegationCompany.Contains(word))
            && cleaned.Except(raw, StringComparer.Ordinal).All(NegationCompany.Contains);
    }

    /// <summary>
    /// Lowercased alphanumeric words with spoken numbers turned into digits, so
    /// "three" in the raw matches "3" in the cleaned output. Space-less CJK
    /// ideographs and kana are emitted individually so inserting punctuation
    /// never inflates word count or breaks containment.
    /// </summary>
    internal static List<string> ContentWords(string text)
    {
        var words = new List<string>();
        var current = new StringBuilder();
        foreach (var rune in Normalize(text).EnumerateRunes())
        {
            if (TextElements.IsAlphanumeric(rune))
            {
                if (IsSpacelessScript(rune))
                {
                    if (current.Length > 0)
                    {
                        words.Add(current.ToString());
                        current.Clear();
                    }
                    words.Add(rune.ToString());
                }
                else
                {
                    current.Append(rune.ToString());
                }
            }
            else if (current.Length > 0)
            {
                words.Add(current.ToString());
                current.Clear();
            }
        }
        if (current.Length > 0)
        {
            words.Add(current.ToString());
        }
        return words;
    }

    private static bool IsSpacelessScript(Rune rune) => rune.Value is
        (>= 0x3040 and <= 0x309F)
        or (>= 0x30A0 and <= 0x30FF)
        or (>= 0x3400 and <= 0x4DBF)
        or (>= 0x4E00 and <= 0x9FFF)
        or (>= 0xF900 and <= 0xFAFF)
        or (>= 0x20000 and <= 0x2FA1F);

    /// <summary>Lowercases and turns spoken number words into digits.</summary>
    internal static string Normalize(string text) =>
#pragma warning disable CA1308 // The gate compares lowercase words, exactly as the macOS port does.
        NumberWord().Replace(text.ToLowerInvariant(), match => NumberWords[match.Value]);
#pragma warning restore CA1308

    /// <summary>Overlap of character trigrams (whitespace ignored), relative to the smaller set.</summary>
    internal static double TrigramSimilarity(string a, string b)
    {
        var ta = Trigrams(a);
        var tb = Trigrams(b);
        if (ta.Count == 0 || tb.Count == 0)
        {
            return a == b ? 1 : 0;
        }
        var intersection = ta.Count(tb.Contains);
        return (double)intersection / Math.Min(ta.Count, tb.Count);
    }

    private static HashSet<string> Trigrams(string s)
    {
        var chars = TextElements.Split(s).Where(element => !TextElements.IsWhitespace(element)).ToList();
        if (chars.Count < 3)
        {
            return chars.Count == 0 ? [] : [string.Concat(chars)];
        }
        var set = new HashSet<string>(StringComparer.Ordinal);
        for (var i = 0; i <= chars.Count - 3; i++)
        {
            set.Add(chars[i] + chars[i + 1] + chars[i + 2]);
        }
        return set;
    }

    private static string Format(double value) => value.ToString("F2", CultureInfo.InvariantCulture);

    [GeneratedRegex("```[a-z]*\n?", RegexOptions.CultureInvariant)]
    private static partial Regex CodeFenceOpener();

    [GeneratedRegex(
        @"^(sure|okay|certainly|of course|great question|here('s| is)|i can('|no)t|as an ai|i'm (sorry|an ai))\b",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex AnswerPattern();

    [GeneratedRegex(
        @"\b(zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|twenty|thirty|forty|fifty|hundred)\b",
        RegexOptions.CultureInvariant)]
    private static partial Regex NumberWord();
}
