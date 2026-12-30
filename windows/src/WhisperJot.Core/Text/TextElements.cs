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

using System.Buffers;
using System.Globalization;
using System.Text;

namespace WhisperJot.Core.Text;

/// <summary>
/// Text measured the way a user sees it: user-perceived characters (grapheme clusters). The macOS app counts and
/// truncates Swift <c>Character</c>s, which are grapheme clusters; counting
/// UTF-16 units instead would split an emoji or an accented letter in half and
/// make the two ports disagree on the same Dictionary entry.
/// </summary>
internal static class TextElements
{
    /// <summary>The first <paramref name="count"/> grapheme clusters of <paramref name="text"/>.</summary>
    public static string Prefix(string text, int count)
    {
        if (text.Length <= count)
        {
            return text;
        }
        var end = 0;
        var taken = 0;
        var enumerator = StringInfo.GetTextElementEnumerator(text);
        while (taken < count && enumerator.MoveNext())
        {
            end = enumerator.ElementIndex + ((string)enumerator.Current).Length;
            taken++;
        }
        return text[..end];
    }

    /// <summary>The grapheme clusters of <paramref name="text"/>, in order.</summary>
    public static List<string> Split(string text)
    {
        var elements = new List<string>(text.Length);
        var enumerator = StringInfo.GetTextElementEnumerator(text);
        while (enumerator.MoveNext())
        {
            elements.Add((string)enumerator.Current);
        }
        return elements;
    }

    /// <summary>Whether a grapheme cluster is whitespace (as Swift's <c>Character.isWhitespace</c>).</summary>
    public static bool IsWhitespace(string element) =>
        element.Length > 0 && Rune.IsWhiteSpace(Rune.GetRuneAt(element, 0));

    // Rune.IsUpper/IsLower cover Lu/Ll only. Swift also includes the
    // Other_Uppercase and Other_Lowercase ranges (UCD 17 PropList, 2026-12-30).
    public static bool IsUppercase(string element)
    {
        if (element.Length == 0)
        {
            return false;
        }
        var rune = Rune.GetRuneAt(element, 0);
        return Rune.IsUpper(rune) || rune.Value is >= 0x2160 and <= 0x216F or >= 0x24B6 and <= 0x24CF
            or >= 0x1F130 and <= 0x1F149 or >= 0x1F150 and <= 0x1F169 or >= 0x1F170 and <= 0x1F189;
    }

    public static bool IsLowercase(string element)
    {
        if (element.Length == 0)
        {
            return false;
        }
        var rune = Rune.GetRuneAt(element, 0);
        return Rune.IsLower(rune) || rune.Value is 0x00AA or 0x00BA or >= 0x02B0 and <= 0x02B8
            or >= 0x02C0 and <= 0x02C1 or >= 0x02E0 and <= 0x02E4 or 0x0345 or 0x037A or 0x10FC
            or >= 0x1D2C and <= 0x1D6A or 0x1D78 or >= 0x1D9B and <= 0x1DBF or 0x2071 or 0x207F
            or >= 0x2090 and <= 0x209C or >= 0x2170 and <= 0x217F or >= 0x24D0 and <= 0x24E9
            or >= 0x2C7C and <= 0x2C7D or >= 0xA69C and <= 0xA69D or 0xA770 or >= 0xA7F1 and <= 0xA7F4
            or >= 0xA7F8 and <= 0xA7F9 or >= 0xAB5C and <= 0xAB5F or 0xAB69 or 0x10780 or >= 0x10783 and <= 0x10785
            or >= 0x10787 and <= 0x107B0 or >= 0x107B2 and <= 0x107BA or >= 0x1E030 and <= 0x1E06D;
    }

    /// <summary>
    /// Whether a rune is in Foundation's <c>CharacterSet.alphanumerics</c>:
    /// letters, marks and numbers of every script.
    /// </summary>
    public static bool IsAlphanumeric(Rune rune) => Rune.GetUnicodeCategory(rune) switch
    {
        UnicodeCategory.UppercaseLetter or UnicodeCategory.LowercaseLetter or UnicodeCategory.TitlecaseLetter
            or UnicodeCategory.ModifierLetter or UnicodeCategory.OtherLetter => true,
        UnicodeCategory.NonSpacingMark or UnicodeCategory.SpacingCombiningMark or UnicodeCategory.EnclosingMark => true,
        UnicodeCategory.DecimalDigitNumber or UnicodeCategory.LetterNumber or UnicodeCategory.OtherNumber => true,
        _ => false,
    };

    /// <summary>
    /// Simple invariant lowercase. Folding to upper case
    /// instead (CA1308) would not do: the folded word is compared with
    /// lowercase lists shared with macOS and handed to a lexicon that expects it.
    /// </summary>
#pragma warning disable CA1308 // see above
    public static string Lowercased(string text) => text.ToLowerInvariant();
#pragma warning restore CA1308

    // Compare canonical spellings without changing the displayed text.
    // Normalize before casing so I + dot and İ take the same expansion
    // (.NET String.Normalize and Unicode SpecialCasing, 2026-12-30).
    public static string Folded(string text) =>
        Lowercased(text.Normalize().Replace("\u0130", "i\u0307", StringComparison.Ordinal)).Normalize();

    /// <summary>How many grapheme clusters <paramref name="text"/> has.</summary>
    public static int Length(string text) => new StringInfo(text).LengthInTextElements;

    // Swift Character.isNewline and .NET SearchValues.Create, 2026-12-30.
    public static readonly SearchValues<char> LineBreaks = SearchValues.Create("\n\r\v\f\u0085\u2028\u2029");

    /// <summary>Trims whitespace but not line breaks, as a quoted CSV cell may end in one.</summary>
    public static string TrimSpaces(string text)
    {
        var start = 0;
        var end = text.Length;
        while (start < end && IsSpace(text[start]))
        {
            start++;
        }
        while (end > start && IsSpace(text[end - 1]))
        {
            end--;
        }
        return text[start..end];

        static bool IsSpace(char c) => char.IsWhiteSpace(c) && !LineBreaks.Contains(c);
    }
}
