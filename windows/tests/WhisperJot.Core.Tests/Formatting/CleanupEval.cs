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
using System.Text.Json;
using System.Text.RegularExpressions;

namespace WhisperJot.Core.Tests.Formatting;

/// <summary>
/// The cleanup eval corpus in shared/eval/cleanup.json, replayed here so the
/// Windows validation gate agrees with the Mac's about what good cleanup looks
/// like. The macOS suite owns the corpus and the live scoring; this side checks
/// the offline half, which is the half that can silently cost a user the
/// feature (a gate that rejects a correct cleanup inserts the raw transcript).
/// </summary>
internal static class CleanupEval
{
    private static readonly JsonSerializerOptions Options = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true,
    };

    internal sealed record Corpus(
        int Version,
        IReadOnlyList<Case> Cases,
        IReadOnlyList<Rejection> MustReject);

    internal sealed record Case(
        string Id,
        string Category,
        string Language,
        string Tone,
        string Raw,
        string Reference,
        IReadOnlyList<string> Contains,
        IReadOnlyList<string> Absent,
        string? Pattern,
        string? AbsentPattern,
        int? MaxWords,
        string? Script,
        string? KnownGap);

    internal sealed record Rejection(string Id, string Raw, string Cleaned, string ReasonPrefix);

    private static readonly Lazy<Corpus> Loaded = new(() =>
    {
        var path = Path.Combine(AppContext.BaseDirectory, "eval", "cleanup.json");
        using var stream = File.OpenRead(path);
        return JsonSerializer.Deserialize<Corpus>(stream, Options)
            ?? throw new InvalidDataException("shared/eval/cleanup.json is empty.");
    });

    public static Corpus Load() => Loaded.Value;

    /// <summary>
    /// Every way <paramref name="output"/> fails <paramref name="expectation"/>;
    /// empty means it passed. Mirrors CleanupEval.failures(of:for:) in the Swift
    /// suite, so both ports read the corpus the same way.
    /// </summary>
    public static IReadOnlyList<string> Failures(string output, Case expectation)
    {
        var text = output.Trim();
        if (text.Length == 0)
        {
            return ["empty output"];
        }

        var problems = new List<string>();
        foreach (var term in expectation.Contains)
        {
            if (!Contains(term, text))
            {
                problems.Add($"missing \"{term}\"");
            }
        }
        foreach (var term in expectation.Absent)
        {
            if (Contains(term, text))
            {
                problems.Add($"should not contain \"{term}\"");
            }
        }
        if (expectation.Pattern is { } pattern && !Matches(pattern, text))
        {
            problems.Add($"does not match /{pattern}/");
        }
        if (expectation.AbsentPattern is { } absent && Matches(absent, text))
        {
            problems.Add($"should not match /{absent}/");
        }
        if (expectation.MaxWords is { } max)
        {
            var words = text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length;
            if (words > max)
            {
                problems.Add($"{words} words, expected at most {max}");
            }
        }
        if (expectation.Script is { } script && LetterShare(script, text) is { } share && share < 0.5)
        {
            var percent = (share * 100).ToString("F0", CultureInfo.InvariantCulture);
            problems.Add($"only {percent}% of letters are {script}");
        }
        return problems;
    }

    /// <summary>
    /// Word-boundary, case-insensitive. Substring matching would make
    /// absent: ["um"] fire on "number".
    /// </summary>
    public static bool Contains(string term, string text)
    {
        if (term.Length == 0)
        {
            return false;
        }
        var lead = IsWordCharacter(term[0]) ? @"\b" : string.Empty;
        var trail = IsWordCharacter(term[^1]) ? @"\b" : string.Empty;
        return Matches(lead + Regex.Escape(term) + trail, text);
    }

    public static bool Matches(string pattern, string text)
    {
        try
        {
            return Regex.IsMatch(text, pattern, RegexOptions.IgnoreCase, TimeSpan.FromSeconds(1));
        }
        catch (ArgumentException)
        {
            return false;
        }
    }

    private static bool IsWordCharacter(char c) => c == '_' || char.IsLetterOrDigit(c);

    /// <summary>Unicode ranges per script name the corpus may ask for.</summary>
    private static readonly Dictionary<string, (int Low, int High)[]> ScriptRanges =
        new(StringComparer.Ordinal)
        {
            ["Arabic"] = [(0x0600, 0x06FF), (0x0750, 0x077F), (0x08A0, 0x08FF), (0xFB50, 0xFDFF), (0xFE70, 0xFEFF)],
            ["Cyrillic"] = [(0x0400, 0x04FF), (0x0500, 0x052F)],
            ["Greek"] = [(0x0370, 0x03FF), (0x1F00, 0x1FFF)],
            ["Han"] = [(0x4E00, 0x9FFF), (0x3400, 0x4DBF)],
            ["Hebrew"] = [(0x0590, 0x05FF)],
            ["Latin"] = [(0x0041, 0x005A), (0x0061, 0x007A), (0x00C0, 0x024F)],
        };

    public static bool IsKnownScript(string name) => ScriptRanges.ContainsKey(name);

    /// <summary>
    /// Share of <paramref name="text"/>'s letters belonging to
    /// <paramref name="script"/>, or null when the script is unknown or the text
    /// has no letters.
    /// </summary>
    public static double? LetterShare(string script, string text)
    {
        if (!ScriptRanges.TryGetValue(script, out var ranges))
        {
            return null;
        }
        var letters = 0;
        var inScript = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (!System.Text.Rune.IsLetter(rune))
            {
                continue;
            }
            letters++;
            foreach (var (low, high) in ranges)
            {
                if (rune.Value >= low && rune.Value <= high)
                {
                    inScript++;
                    break;
                }
            }
        }
        return letters == 0 ? null : (double)inScript / letters;
    }
}
