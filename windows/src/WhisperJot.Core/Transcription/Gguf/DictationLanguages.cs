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
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>A language to dictate in.</summary>
/// <param name="Code">Its code, as the models use it.</param>
/// <param name="Name">What Settings calls it.</param>
public sealed record DictationLanguage(string Code, string Name);

/// <summary>
/// The languages the on-device models are chosen by and told. Cloud services
/// detect the language themselves and are not asked.
/// </summary>
public static class DictationLanguages
{
    /// <summary>Let the model hear which language it is.</summary>
    public const string Auto = "auto";

    /// <summary>Every language on offer, by name, after the two that are not languages.</summary>
    public static IReadOnlyList<DictationLanguage> All { get; } =
    [
        new(Auto, "Detect automatically"),
        .. new DictationLanguage[]
        {
            new("ar", "Arabic"), new("az", "Azerbaijani"), new("bn", "Bangla"), new("bg", "Bulgarian"),
            new("yue", "Cantonese"), new("ca", "Catalan"), new("zh", "Chinese (Mandarin)"), new("hr", "Croatian"),
            new("cs", "Czech"), new("da", "Danish"), new("nl", "Dutch"), new("en", "English"), new("et", "Estonian"),
            new("fil", "Filipino"), new("fi", "Finnish"), new("fr", "French"), new("de", "German"), new("el", "Greek"),
            new("he", "Hebrew"), new("hi", "Hindi"), new("hu", "Hungarian"), new("id", "Indonesian"),
            new("it", "Italian"), new("ja", "Japanese"), new("km", "Khmer"), new("ko", "Korean"), new("lv", "Latvian"),
            new("lt", "Lithuanian"), new("mk", "Macedonian"), new("ms", "Malay"), new("mt", "Maltese"),
            new("no", "Norwegian"), new("fa", "Persian"), new("pl", "Polish"), new("pt", "Portuguese"),
            new("ro", "Romanian"), new("ru", "Russian"), new("sk", "Slovak"), new("sl", "Slovenian"),
            new("es", "Spanish"), new("sv", "Swedish"), new("th", "Thai"), new("tr", "Turkish"), new("uk", "Ukrainian"),
            new("vi", "Vietnamese"),
        },
    ];

    /// <summary>The language in use: the chosen one, else Windows' own, else English.</summary>
    /// <param name="chosen">The setting; empty follows Windows.</param>
    /// <param name="system">Windows' language, as a code.</param>
    public static string Resolve(string? chosen, string system)
    {
        var code = string.IsNullOrEmpty(chosen) ? Canonical(system) : Canonical(chosen);
        return All.Any(language => language.Code == code) ? code : "en";
    }

    /// <summary>
    /// The language the on-device models are chosen by and told: the one picked
    /// for them, else the only one the user speaks, else Windows' own. Someone who
    /// speaks several is heard rather than told: naming one would bend the others.
    /// </summary>
    /// <param name="settings">The settings.</param>
    /// <param name="system">Windows' language, as a code.</param>
    public static string InUse(SettingsSnapshot settings, string system)
    {
        ArgumentNullException.ThrowIfNull(settings);
        var spoken = settings.SpokenLanguageCodes;
        if (!string.IsNullOrEmpty(settings.DictationLanguage) || spoken.Count == 0)
        {
            return Resolve(settings.DictationLanguage, system);
        }
        var only = spoken.Count == 1 ? Canonical(spoken[0]) : Auto;
        return All.Any(language => language.Code == only) ? only : Auto;
    }

    /// <summary>Windows' display language, as a code.</summary>
    public static string System() => CultureInfo.CurrentUICulture.TwoLetterISOLanguageName;

    /// <summary>What Settings calls <paramref name="code"/>.</summary>
    public static string Name(string code) => All.FirstOrDefault(language => language.Code == code)?.Name ?? code;

    /// <summary>Windows says Norwegian as Bokmål or Nynorsk, and Filipino as either of its codes.</summary>
    internal static string Canonical(string code) => code switch
    {
        "nb" or "nn" => "no",
        "tl" => "fil",
        "iw" => "he",
        _ => code,
    };
}
