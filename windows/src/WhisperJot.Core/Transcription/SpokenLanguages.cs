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
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Transcription;

/// <summary>A writing system, by the Unicode blocks its letters are in.</summary>
internal enum LanguageScript
{
    Latin, Arabic, Armenian, Bengali, Chinese, Cyrillic, Devanagari, Georgian, Greek, Gujarati, Gurmukhi,
    Hebrew, Japanese, Kannada, Korean, Malayalam, Sinhala, Tamil, Telugu, Thai,
}

/// <summary>A language someone can say they speak.</summary>
/// <param name="Code">ISO 639-1.</param>
public sealed record SpokenLanguage(string Code)
{
    /// <summary>What it is written in.</summary>
    internal LanguageScript Script { get; init; }

    /// <summary>Its name, as Windows says it: "Persian".</summary>
    public string Name => CultureInfo.GetCultureInfo(Code).DisplayName;
}

/// <summary>
/// The languages the user says they dictate in; none means "work it out".
/// </summary>
/// <remarks>
/// The port of the macOS app's <c>SpokenLanguages</c>, pinned by
/// <c>shared/vectors/spoken-languages.json</c>. Two uses. A service that takes a
/// language hint gets one. And an answer written in a script none of them uses
/// is a model that misheard: "no" came back as the Bengali "না" on 2026-12-25
/// and was typed.
/// </remarks>
public sealed class SpokenLanguages
{
    private static readonly (LanguageScript Script, string Codes)[] Written =
    [
        (LanguageScript.Latin, "af az bs ca cs cy da de en es et fi fr gl hr hu id is it lt lv ms mt nl no pl pt ro sk sl sv sw tl tr vi"),
        (LanguageScript.Arabic, "ar fa ur"),
        (LanguageScript.Cyrillic, "be bg kk mk ru sr uk"),
        (LanguageScript.Bengali, "bn"),
        (LanguageScript.Greek, "el"),
        (LanguageScript.Gujarati, "gu"),
        (LanguageScript.Hebrew, "he"),
        (LanguageScript.Devanagari, "hi mr ne"),
        (LanguageScript.Armenian, "hy"),
        (LanguageScript.Japanese, "ja"),
        (LanguageScript.Georgian, "ka"),
        (LanguageScript.Kannada, "kn"),
        (LanguageScript.Korean, "ko"),
        (LanguageScript.Malayalam, "ml"),
        (LanguageScript.Gurmukhi, "pa"),
        (LanguageScript.Sinhala, "si"),
        (LanguageScript.Tamil, "ta"),
        (LanguageScript.Telugu, "te"),
        (LanguageScript.Thai, "th"),
        (LanguageScript.Chinese, "zh"),
    ];

    /// <summary>Creates the set from ISO 639-1 codes, as every service here takes them.</summary>
    public SpokenLanguages(IReadOnlyList<string> codes) => Codes = codes;

    /// <summary>Nobody said: each service works it out.</summary>
    public static SpokenLanguages Automatic { get; } = new([]);

    /// <summary>The languages the services here have in common, by code.</summary>
    public static IReadOnlyList<SpokenLanguage> Catalog { get; } =
    [
        .. Written
            .SelectMany(row => row.Codes.Split(' ').Select(code => new SpokenLanguage(code) { Script = row.Script }))
            .OrderBy(language => language.Code, StringComparer.Ordinal),
    ];

    /// <summary>The chosen codes.</summary>
    public IReadOnlyList<string> Codes { get; }

    private string? Only => Codes.Count == 1 ? Codes[0] : null;

    /// <summary>
    /// The form fields that tell a service the languages, from the vendors'
    /// references as of 2026-12-25. OpenAI takes a list (<c>languages[]</c>,
    /// gpt-transcribe). ElevenLabs (<c>language_code</c>), xAI and OpenRouter
    /// (<c>language</c>) take one, so someone who switches between two gets
    /// none: naming either would bend the other. Microsoft holds the model to
    /// the one it is given, and Gemini has its own field (<see cref="GeminiClient"/>).
    /// </summary>
    internal IReadOnlyList<(string Name, string Value)> HintFields(TranscriptionProvider provider) => provider switch
    {
        TranscriptionProvider.OpenAI => [.. Codes.Select(code => ("languages[]", code))],
        TranscriptionProvider.ElevenLabs when Only is { } code => [("language_code", code)],
        TranscriptionProvider.Xai or TranscriptionProvider.OpenRouter when Only is { } code => [("language", code)],
        _ => [],
    };

    /// <summary>
    /// Sends with <paramref name="hints"/>, and once more without them if they
    /// are refused: a code one service does not know must never cost a dictation.
    /// </summary>
    internal static async Task<TResult> SendingAsync<THint, TResult>(
        IReadOnlyList<THint> hints, Func<IReadOnlyList<THint>, Task<TResult>> send)
    {
        try
        {
            return await send(hints).ConfigureAwait(false);
        }
        catch (TranscriptionException e) when (e.Kind == TranscriptionErrorKind.BadRequest && hints.Count > 0 && !AudioLimits.IsLimit(e))
        {
            return await send([]).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Whether someone speaking these languages could have said
    /// <paramref name="text"/>: false only when it has letters and every one is
    /// in a script that none of them is written in. Latin always counts, because
    /// names and technical words come out in it whatever the language around them.
    /// </summary>
    public bool CouldHaveWritten(string text)
    {
        ArgumentNullException.ThrowIfNull(text);
        var scripts = new List<LanguageScript>();
        foreach (var code in Codes)
        {
            if (Catalog.FirstOrDefault(language => language.Code == code) is not { } known)
            {
                return true;
            }
            scripts.Add(known.Script);
        }
        if (scripts.Count == 0)
        {
            return true;
        }
        var hasLetters = false;
        foreach (var rune in text.EnumerateRunes())
        {
            if (!Rune.IsLetter(rune))
            {
                continue;
            }
            hasLetters = true;
            if (IsIn(rune.Value, LanguageScript.Latin) || scripts.Any(script => IsIn(rune.Value, script)))
            {
                return true;
            }
        }
        return !hasLetters;
    }

    private static bool IsIn(int letter, LanguageScript script) => script switch
    {
        // With its accents and full-width forms.
        LanguageScript.Latin => letter is (>= 0x0041 and <= 0x024F) or (>= 0x1E00 and <= 0x1EFF) or (>= 0xFF21 and <= 0xFF5A),
        LanguageScript.Arabic => letter is (>= 0x0600 and <= 0x06FF) or (>= 0x0750 and <= 0x077F) or (>= 0x08A0 and <= 0x08FF)
            or (>= 0xFB50 and <= 0xFDFF) or (>= 0xFE70 and <= 0xFEFF),
        LanguageScript.Armenian => letter is >= 0x0530 and <= 0x058F,
        LanguageScript.Bengali => letter is >= 0x0980 and <= 0x09FF,
        LanguageScript.Chinese => letter is (>= 0x3400 and <= 0x4DBF) or (>= 0x4E00 and <= 0x9FFF) or (>= 0xF900 and <= 0xFAFF)
            or (>= 0x20000 and <= 0x3134F),
        LanguageScript.Cyrillic => letter is (>= 0x0400 and <= 0x052F) or (>= 0x1C80 and <= 0x1C8F) or (>= 0x2DE0 and <= 0x2DFF)
            or (>= 0xA640 and <= 0xA69F),
        LanguageScript.Devanagari => letter is (>= 0x0900 and <= 0x097F) or (>= 0xA8E0 and <= 0xA8FF),
        LanguageScript.Georgian => letter is (>= 0x10A0 and <= 0x10FF) or (>= 0x1C90 and <= 0x1CBF) or (>= 0x2D00 and <= 0x2D2F),
        LanguageScript.Greek => letter is (>= 0x0370 and <= 0x03FF) or (>= 0x1F00 and <= 0x1FFF),
        LanguageScript.Gujarati => letter is >= 0x0A80 and <= 0x0AFF,
        LanguageScript.Gurmukhi => letter is >= 0x0A00 and <= 0x0A7F,
        LanguageScript.Hebrew => letter is (>= 0x0590 and <= 0x05FF) or (>= 0xFB1D and <= 0xFB4F),
        LanguageScript.Japanese => letter is (>= 0x3040 and <= 0x30FF) or (>= 0x31F0 and <= 0x31FF) or (>= 0xFF66 and <= 0xFF9F)
            || IsIn(letter, LanguageScript.Chinese),
        LanguageScript.Kannada => letter is >= 0x0C80 and <= 0x0CFF,
        LanguageScript.Korean => letter is (>= 0x1100 and <= 0x11FF) or (>= 0x3130 and <= 0x318F) or (>= 0xAC00 and <= 0xD7AF)
            || IsIn(letter, LanguageScript.Chinese),
        LanguageScript.Malayalam => letter is >= 0x0D00 and <= 0x0D7F,
        LanguageScript.Sinhala => letter is >= 0x0D80 and <= 0x0DFF,
        LanguageScript.Tamil => letter is >= 0x0B80 and <= 0x0BFF,
        LanguageScript.Telugu => letter is >= 0x0C00 and <= 0x0C7F,
        LanguageScript.Thai => letter is >= 0x0E00 and <= 0x0E7F,
        _ => false,
    };
}
