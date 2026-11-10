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

    /// <summary>Whether a grapheme cluster is an uppercase letter (as Swift's <c>Character.isUppercase</c>).</summary>
    public static bool IsUppercase(string element) =>
        element.Length > 0 && Rune.IsUpper(Rune.GetRuneAt(element, 0));

    /// <summary>Whether a grapheme cluster is a lowercase letter (as Swift's <c>Character.isLowercase</c>).</summary>
    public static bool IsLowercase(string element) =>
        element.Length > 0 && Rune.IsLower(Rune.GetRuneAt(element, 0));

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
    /// Lowercase, as Swift's <c>String.lowercased()</c>. Folding to upper case
    /// instead (CA1308) would not do: the folded word is compared with
    /// lowercase lists shared with macOS and handed to a lexicon that expects it.
    /// </summary>
#pragma warning disable CA1308 // see above
    public static string Lowercased(string text) => text.ToLowerInvariant();
#pragma warning restore CA1308

    /// <summary>How many grapheme clusters <paramref name="text"/> has.</summary>
    public static int Length(string text) => new StringInfo(text).LengthInTextElements;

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

        static bool IsSpace(char c) => char.IsWhiteSpace(c) && c is not ('\n' or '\r' or '\v' or '\f' or '\u0085' or '\u2028' or '\u2029');
    }
}
