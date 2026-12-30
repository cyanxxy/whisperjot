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
        ["ten"] = "10", ["eleven"] = "11", ["twelve"] = "12", ["thirteen"] = "13",
        ["fourteen"] = "14", ["fifteen"] = "15", ["sixteen"] = "16", ["seventeen"] = "17",
        ["eighteen"] = "18", ["nineteen"] = "19", ["twenty"] = "20", ["thirty"] = "30",
        ["forty"] = "40", ["fifty"] = "50", ["sixty"] = "60", ["seventy"] = "70",
        ["eighty"] = "80", ["ninety"] = "90", ["hundred"] = "100",
    };

    private static readonly Dictionary<string, string> Digits = new(NumberWords, StringComparer.Ordinal)
    {
        ["twee"] = "2", ["drie"] = "3", ["quatorze"] = "14", ["dos"] = "2", ["دو"] = "۲",
    };

    private static readonly HashSet<string> Negations = new(StringComparer.Ordinal)
    {
        "not", "never", "no", "nicht", "kein", "keine", "keinen", "nie", "pas", "jamais",
        "nunca", "jamás", "niet", "geen", "nooit", "non", "não", "не", "никогда",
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
        var original = MeaningTokens(raw);
        var proposed = MeaningTokens(cleaned);
        if (ChangedNegation(original, proposed, raw))
        {
            return GateVerdict.Fail("negation_lost");
        }

        if (rawWords.Count == 0)
        {
            return proposed.Exists(IsNumber) ? GateVerdict.Fail("quantity_changed") : GateVerdict.Ok;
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
        var amounts = Quantities(proposed, corrections: false);
        if (!Quantities(original, corrections: false).SequenceEqual(amounts)
            && !Quantities(original, corrections: true).SequenceEqual(amounts)
            && !MeaningTokens(cleaned, original).SequenceEqual(original))
        {
            return GateVerdict.Fail("quantity_changed");
        }
        return GateVerdict.Ok;
    }

    // ContentWords erases the signs, currency and decimal separators.
    // .NET regex character classes and source generators, checked 2026-12-30.
    [GeneratedRegex(@"[\p{L}\p{M}]+(?:'[tT]\b)?|\d+(?:[.,:٫٬/]\d+)*|[.,]\d+|[+±−%‰٪°/²³\p{Sc}-]|[.,?]|\n\n?", RegexOptions.CultureInvariant)]
    private static partial Regex MeaningToken();

    private static readonly Dictionary<string, string[]> Punctuation = new(StringComparer.Ordinal)
    {
        ["."] = ["period"], [","] = ["comma"], ["?"] = ["question", "mark"],
        ["\n"] = ["new", "line"], ["\n\n"] = ["new", "paragraph"],
    };

    private static List<string> MeaningTokens(string text, List<string>? commands = null)
    {
        var originals = MeaningToken().Matches(text.Replace('’', '\'').Replace("\r\n", "\n", StringComparison.Ordinal));
        var words = originals.Select(m => TextElements.Lowercased(m.Value)).ToArray();
        var result = new List<string>(words.Length);
        int i = 0;
        while (i < words.Length)
        {
            var word = words[i++];
            if (Punctuation.TryGetValue(word, out var command))
            {
                // A spoken punctuation command can look like a unit. Only
                // restore the phrase at the same position after a number.
                if (commands is not null && result.Count > 0 && IsNumber(result[^1])
                    && commands.Skip(result.Count).Take(command.Length).SequenceEqual(command))
                {
                    result.AddRange(command);
                }
                continue;
            }
            if (word is "um" or "uh" or "uhm" or "er" or "erm" or "ah" or "hmm")
            {
                continue;
            }
            if (word == "cannot" || word.EndsWith("n't", StringComparison.Ordinal))
            {
                var stem = word == "cannot" ? "can" : word[..^3];
                result.Add(stem switch { "ca" => "can", "wo" => "will", _ => stem });
                result.Add("not");
            }
            else if (Digits.TryGetValue(word, out var value))
            {
                int next = i < words.Length && words[i] == "-" ? i + 1 : i;
                if (value.Length == 2 && value != "10" && value[^1] == '0'
                    && next < words.Length && Digits.TryGetValue(words[next], out var units) && units.Length == 1 && units != "0")
                {
                    result.Add(value[0] + units);
                    i = next + 1;
                }
                else if (i + 1 < words.Length && Digits.TryGetValue(words[i], out var minutes)
                    && minutes.Length == 2 && words[i + 1] is "am" or "pm")
                {
                    result.Add(value + ":" + minutes);
                    i++;
                }
                else
                {
                    result.Add(value);
                }
            }
            else if (result.Count > 0 && (IsNumber(result[^1]) || result[^1] is "°" or "/")
                && word.Length <= 3 && word is not ("am" or "pm") && !Negations.Contains(word))
            {
                // Unit symbols are case-sensitive (mW and MW).
                result.Add(originals[i - 1].Value);
            }
            else
            {
                result.Add(word);
            }
        }
        return result;
    }

    private static bool IsNumber(string word) => char.IsDigit(word[^1]);

    // Treat the following word as a possible unit, including unfamiliar
    // ones. A correction can retire only the amount it immediately replaces.
    private static List<string> Quantities(List<string> words, bool corrections)
    {
        var result = new List<string>();
        int last = -1;
        for (int i = 0; i < words.Count; i++)
        {
            if (!IsNumber(words[i]))
            {
                continue;
            }
            int start = i;
            while (start > 0 && IsPrefix(words[start - 1]))
            {
                start--;
            }
            if (corrections && last >= 0 && start - last <= 6)
            {
                var between = words[(last + 1)..start];
                // A repeated unit can precede the correction ("2 kg, actually 3 kg").
                if (i + 1 < words.Count && between.Count > 0 && between[0] == words[i + 1])
                {
                    between.RemoveAt(0);
                    if (between.Count >= 3 && between[^3..] is ["nee", "sorry", "om"])
                    {
                        between = between[^3..];
                    }
                }
                if (string.Join(' ', between) is "actually" or "actually no" or "actually no number" or "no wait"
                    or "no sorry" or "i mean" or "scratch that" or "nee sorry om")
                {
                    result.RemoveAt(result.Count - 1);
                }
            }
            int end = i + 1;
            if (end < words.Count && words[end] is "%" or "‰" or "٪" or "°")
            {
                end++;
            }
            if (end < words.Count && !IsNumber(words[end]))
            {
                end++;
            }
            if (end < words.Count && words[end] is "²" or "³")
            {
                end++;
            }
            if (end + 1 < words.Count && words[end] == "/")
            {
                end += 2;
            }
            result.Add(string.Join(' ', words[start..end]));
            last = i;
        }
        return result;
    }

    private static bool IsPrefix(string word) =>
        word is "+" or "-" or "−" or "±" or "minus" or "plus" or "negative" or "positive" or "usd" or "eur" or "gbp"
        || char.GetUnicodeCategory(word[0]) == UnicodeCategory.CurrencySymbol;

    private static bool IsWeekday(string word) =>
        word is "monday" or "tuesday" or "wednesday" or "thursday" or "friday" or "saturday" or "sunday";

    [GeneratedRegex(@"[\p{L}\d][ \t,]+no[ \t,]+sorry[ \t,]+[\p{L}\d]", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex SameClauseCorrection();

    private static bool ChangedNegation(List<string> raw, List<string> cleaned, string source)
    {
        if ((!raw.Exists(Negations.Contains) && !cleaned.Exists(Negations.Contains)) || raw.SequenceEqual(cleaned))
        {
            return false;
        }
        // "Don't call him, actually do call him": require a restatement of
        // the same words so an unrelated "actually" cannot excuse a loss.
        var marker = raw.IndexOf("actually");
        if (marker >= 0 && raw[(marker + 1)..].SequenceEqual(cleaned)
            && raw[..marker].Where(w => w != "not").SequenceEqual(cleaned) && raw[..marker].Count(w => w == "not") == 1)
        {
            return false;
        }
        // A correction marker's "no" is not a negated clause. Otherwise
        // compare the surrounding words too: even one "not" can move.
        if (cleaned.Exists(Negations.Contains))
        {
            return true;
        }
        for (int i = 0; i < raw.Count; i++)
        {
            if (!Negations.Contains(raw[i]))
            {
                continue;
            }
            if (raw[i] != "no" || i == 0 || i + 1 >= raw.Count)
            {
                return true;
            }
            if (raw[i + 1] == "sorry" && i + 2 < raw.Count)
            {
                var previous = raw[i - 1];
                var replacement = raw[i + 2];
                var sameKind = (IsWeekday(previous) && IsWeekday(replacement))
                    || (IsNumber(previous) && IsNumber(replacement));
                return !sameKind || !SameClauseCorrection().IsMatch(source)
                    || !raw[..(i - 1)].SequenceEqual(cleaned.Take(i - 1))
                    || !raw[(i + 2)..].SequenceEqual(cleaned.Skip(i - 1));
            }
            if (raw[i + 1] == "wait" && IsNumber(raw[i - 1]) && i + 2 < raw.Count && IsNumber(raw[i + 2]))
            {
                continue;
            }
            if (raw[i - 1] == "actually" && i >= 2 && IsNumber(raw[i - 2])
                && (IsNumber(raw[i + 1]) || raw[i + 1] == "number"))
            {
                continue;
            }
            return true;
        }
        return false;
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
        @"\b(zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred)\b",
        RegexOptions.CultureInvariant)]
    private static partial Regex NumberWord();
}
