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

using System.Text.RegularExpressions;
using WhisperJot.Core.Text;

namespace WhisperJot.Core.Formatting;

/// <summary>A Dictionary rule: whenever <paramref name="Wrong"/> is heard, write <paramref name="Right"/>.</summary>
/// <param name="Wrong">The misspelling or mishearing, matched case-insensitively as a whole word.</param>
/// <param name="Right">The canonical spelling.</param>
public sealed record ReplacementRule(string Wrong, string Right);

/// <summary>
/// Applies Dictionary rules deterministically after the model. This is the
/// Dictionary's hard guarantee: it runs on every path, whichever service
/// transcribed and whether or not the tone pass ran. One pass over the text,
/// every rule at once: applied one after another, a later rule could rewrite
/// an earlier rule's output. Pinned by shared/vectors/replacements.json.
/// </summary>
public static class ReplacementEngine
{
    /// <summary>
    /// Returns <paramref name="text"/> with every rule applied. At each position
    /// the longest wrong form wins; of two rules with the same wrong form, the
    /// first one given wins (the Dictionary passes them in priority order).
    /// </summary>
    public static string Apply(IReadOnlyList<ReplacementRule> rules, string text)
    {
        ArgumentNullException.ThrowIfNull(rules);
        ArgumentNullException.ThrowIfNull(text);
        // Every rule goes into the pattern. Unlike ICU on macOS, which needs a
        // prefilter there, .NET analyses an alternation of literals as a set and
        // handles a few thousand of them in tens of milliseconds; the output
        // is the same either way, since a filter only skips rules that cannot match.
        var candidates = Ordered(rules);
        if (candidates.Count == 0)
        {
            return text;
        }
        // One capture group per rule, so a match names its rule exactly.
        // Lookarounds instead of \b: a word boundary never matches when the
        // wrong form starts or ends with punctuation ("e.g.", "c++"). Escaped
        // literals with no quantifier: a user's rule cannot make this backtrack
        // beyond one try per rule per position.
        // ICU regexp and Microsoft .NET character classes, checked 2026-12-30.
        // .NET \w omits spacing and enclosing marks, letter numbers and join controls.
        const string Word = @"[\p{L}\p{M}\p{Nd}\p{Nl}\p{Pc}\u200C\u200D]";
        var alternatives = string.Join('|', candidates.Select(r => $"({Regex.Escape(r.Wrong)})"));
        return Regex.Replace(
            text,
            $@"(?<!{Word})(?:{alternatives})(?!{Word})",
            match =>
            {
                var group = 1;
                while (!match.Groups[group].Success)
                {
                    group++;
                }
                var rule = candidates[group - 1];
                return PropagateCase(match.Value, rule.Right, rule.Wrong);
            },
            RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    }

    /// <summary>
    /// The order the pattern tries rules in: longest wrong form first, ties and
    /// duplicates in the order given. Matches the Swift oracle exactly.
    /// </summary>
    internal static List<ReplacementRule> Ordered(IReadOnlyList<ReplacementRule> rules)
    {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        return rules
            .Where(r => r.Wrong.Length > 0 && seen.Add(r.Wrong))
            .OrderByDescending(r => r.Wrong.Length)
            .ToList();
    }

    /// <summary>
    /// "KUBERNETES" stays capitals and a sentence-initial match is capitalised,
    /// unless the rule carries EXPLICIT casing: its right side contains an
    /// uppercase letter (gRPC, iPhone), or its wrong side does ("NPM" → "npm" is
    /// a deliberate lowercase rule that capital-propagation would silently undo).
    /// </summary>
    internal static string PropagateCase(string original, string replacement, string wrong = "")
    {
        var hasExplicitCasing = TextElements.Split(replacement).Any(TextElements.IsUppercase)
            || TextElements.Split(wrong).Any(TextElements.IsUppercase)
            || (wrong.Length > 0 && string.Equals(wrong, replacement, StringComparison.OrdinalIgnoreCase));
        if (hasExplicitCasing)
        {
            return replacement;
        }
        var elements = TextElements.Split(original);
        // Digits and scripts without case ("24/7", Arabic, Chinese) equal their
        // own uppercase form too, so ALL-CAPS needs an actual capital.
        if (elements.Count > 1 && elements.Any(TextElements.IsUppercase)
            && string.Equals(original, original.ToUpperInvariant(), StringComparison.Ordinal))
        {
            return replacement.ToUpperInvariant();
        }
        if (elements.Count > 0 && TextElements.IsUppercase(elements[0]) && replacement.Length > 0)
        {
            var first = TextElements.Prefix(replacement, 1);
            return first.ToUpperInvariant() + replacement[first.Length..];
        }
        return replacement;
    }
}
