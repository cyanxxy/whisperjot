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
using WhisperJot.Core.Text;

namespace WhisperJot.Core.Formatting;

/// <summary>Removes a single trailing subtitle credit from a local model's transcript.</summary>
public static class LocalTranscriptHygiene
{
    // Match the Swift filter. Ordinary sign-offs are never credits.
    private const int ShortestSuffix = 4;
    private static readonly string[] Phrases =
    [
        "Subtitles by the Amara.org community",
        "Subtitles by Amara.org",
        "Subtitles created by the Amara.org community",
        "Subtitling by the Amara.org community",
        "Amara.org",
        "Transcription by CastingWords.com",
        "Transcription by CastingWords",
        "Subs by HoneyBunny.yarn",
        "Sous-titrage Société Radio-Canada",
        "Sous-titrage ST' 501",
        "Sous-titres réalisés par la communauté d'Amara.org",
        "Sous-titres par la communauté d'Amara.org",
        "Untertitel der Amara.org-Community",
    ];

    private static readonly string[][] Credits = [.. Phrases
        .Select(phrase => Tokens(phrase).Select(t => t.Word).ToArray())
        .OrderByDescending(credit => credit.Length)];

    /// <summary>An empty result means the model returned only a credit.</summary>
    public static string Apply(string text)
    {
        ArgumentNullException.ThrowIfNull(text);
        text = text.Trim();
        var spoken = Tokens(text);
        foreach (var credit in Credits)
        {
            if (credit.Length > spoken.Count || (credit.Length < ShortestSuffix && credit.Length != spoken.Count))
            {
                continue;
            }
            int first = spoken.Count - credit.Length;
            if (!spoken.Skip(first).Select(t => t.Word).SequenceEqual(credit, StringComparer.OrdinalIgnoreCase))
            {
                continue;
            }
            if (first == 0)
            {
                return string.Empty;
            }
            // Only trim the join. The leading sign in "-17" belongs to the speaker.
            int cut = spoken[first].Start;
            while (cut > 0 && (char.IsWhiteSpace(text[cut - 1]) || text[cut - 1] is ',' or ';' or ':' or '-' or '–' or '—'))
            {
                cut--;
            }
            return text[..cut];
        }
        return text;
    }

    // Rune.IsNumber and UTF-16 offsets (.NET 10 reference, checked 2026-12-30).
    // Compare normalized words but keep the exact prefix from the original string.
    private static List<(string Word, int Start)> Tokens(string text)
    {
        var tokens = new List<(string Word, int Start)>();
        int start = -1;
        int offset = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (start < 0 && (Rune.IsLetter(rune) || Rune.IsNumber(rune)))
            {
                start = offset;
            }
            else if (start >= 0 && !TextElements.IsAlphanumeric(rune))
            {
                tokens.Add((text[start..offset].Normalize(), start));
                start = -1;
            }
            offset += rune.Utf16SequenceLength;
        }
        if (start >= 0)
        {
            tokens.Add((text[start..].Normalize(), start));
        }
        return tokens;
    }
}
