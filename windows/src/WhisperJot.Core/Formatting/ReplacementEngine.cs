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
/// transcribed and whether or not the tone pass ran. Pinned by
/// shared/vectors/replacements.json.
/// </summary>
public static class ReplacementEngine
{
    /// <summary>Returns <paramref name="text"/> with every rule applied.</summary>
    public static string Apply(IReadOnlyList<ReplacementRule> rules, string text)
    {
        if (rules.Count == 0)
        {
            return text;
        }
        var result = text;
        // Longest wrong-form first, so "gemini api" wins over "gemini".
        foreach (var rule in rules.OrderByDescending(r => r.Wrong.Length))
        {
            if (rule.Wrong.Length == 0)
            {
                continue;
            }
            // Lookarounds instead of \b: a word boundary never matches when the
            // wrong form starts or ends with punctuation ("e.g.", "c++").
            var pattern = $@"(?<![\w]){Regex.Escape(rule.Wrong)}(?![\w])";
            // An escaped literal between lookarounds matches in linear time, so a
            // user's rule cannot stall a dictation however it is written.
            result = Regex.Replace(
                result,
                pattern,
                match => PropagateCase(match.Value, rule.Right, rule.Wrong),
                RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
        }
        return result;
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
        if (elements.Count > 1 && string.Equals(original, original.ToUpperInvariant(), StringComparison.Ordinal))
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
