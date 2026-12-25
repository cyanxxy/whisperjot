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

/// <summary>
/// Every model this PC can run: Parakeet, the catalog both apps share, two more
/// that only Windows offers, and the files the user imported.
/// </summary>
/// <remarks>
/// On macOS Parakeet and the GGUF models are two services, and the settings and
/// History name them so; here both run on transcribe.cpp, so one list holds
/// them and <see cref="ServiceFor"/> says which service a model belongs to.
/// </remarks>
public static class LocalModels
{
    /// <summary>
    /// Cohere's multilingual model. The pin is Hex's (<c>artifacts.rs</c> at
    /// ae1cdf7, MIT, read 2026-11-23); Apache-2.0 per the Hugging Face API. It
    /// cannot detect the language, so it is always told one.
    /// </summary>
    public static GgufModel CohereTranscribe { get; } = new(
        "cohere_transcribe", "Cohere Transcribe",
        "14 languages · the most accurate here",
        "handy-computer/cohere-transcribe-03-2026-gguf",
        "dfa4adebb64f3076b7b6b90b721275cc069cb421",
        "cohere-transcribe-03-2026-Q8_0.gguf", 2_410_655_232,
        "931916663432fd895423a4291a8400221802b288967ca2d435fc5e3141c9e71e",
        "cohere_asr", ["en", "fr", "de", "es", "it", "pt", "nl", "pl", "el", "ar", "ja", "zh", "vi", "ko"],
        "Apache-2.0");

    /// <summary>
    /// The National Library of Sweden's Whisper, as KBLab's own whisper.cpp
    /// file. Stored under its own name: NB-Whisper's file has the same name and
    /// the same size, and "installed" is judged by size. Pin as above.
    /// </summary>
    public static GgufModel KbWhisperMedium { get; } = new(
        "kb_whisper_medium", "KB-Whisper Medium",
        "Swedish · the National Library of Sweden's model",
        "KBLab/kb-whisper-medium",
        "0abe10b9d7f75d0902656e5c06c5c4d549604dc5",
        "ggml-model-q5_0.bin", 539_212_484,
        "7f8762e0ade9e0073674c0d5acae942a0b1ea98add9baa008ee89c94eaba43d0",
        "whisper", ["sv"], "Apache-2.0", StoredAs: "kb-whisper-medium-q5_0.bin");

    /// <summary>
    /// Silero VAD v6.2 (MIT): says whether anyone spoke. Not a transcription
    /// model and never listed as one; it downloads with the first of those.
    /// </summary>
    public static GgufModel SpeechDetector { get; } = new(
        "silero_vad_v6_2", "the speech detector", "",
        "handy-computer/silero-vad-v6.2-gguf",
        "a9b2d61c20ae4ddf3644edb34969e8185a485448",
        "silero-vad-v6.2-F32.gguf", 1_241_056,
        "0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6",
        "silero_vad", [], "MIT");

    /// <summary>The models with a download, in the order Settings lists them.</summary>
    public static IReadOnlyList<GgufModel> BuiltIn { get; } =
        [.. ParakeetModel.All, .. GgufCatalog.All, CohereTranscribe, KbWhisperMedium];

    /// <summary>The service a model belongs to, as the macOS app names them.</summary>
    public static TranscriptionProvider ServiceFor(GgufModel model)
    {
        ArgumentNullException.ThrowIfNull(model);
        return ParakeetModel.All.Any(parakeet => parakeet.Id == model.Id)
            ? TranscriptionProvider.Parakeet
            : TranscriptionProvider.Gguf;
    }

    /// <summary>
    /// The model a service runs under these settings: the chosen one, else its
    /// first choice for the language. Null when a chosen import has been removed:
    /// another model in its place would be one the user never picked.
    /// </summary>
    /// <param name="service">An on-device service.</param>
    /// <param name="settings">The settings.</param>
    /// <param name="imported">The files the user imported.</param>
    /// <param name="systemLanguage">Windows' language, as a two- or three-letter code.</param>
    public static GgufModel? Chosen(
        TranscriptionProvider service, SettingsSnapshot settings, IReadOnlyList<GgufModel> imported, string systemLanguage)
    {
        ArgumentNullException.ThrowIfNull(settings);
        ArgumentNullException.ThrowIfNull(imported);
        if (service == TranscriptionProvider.Parakeet)
        {
            return ParakeetModel.All.FirstOrDefault(model => model.Id == settings.ParakeetVariant) ?? ParakeetModel.V3;
        }
        if (settings.GgufModelId is { Length: > 0 } id)
        {
            return BuiltIn.Concat(imported).FirstOrDefault(model => model.Id == id);
        }
        var language = DictationLanguages.InUse(settings, systemLanguage);
        return LocalModelAdvice.For(language)
            .Select(advice => advice.Model)
            .First(model => ServiceFor(model) == TranscriptionProvider.Gguf);
    }

    /// <summary>The settings with <paramref name="model"/> chosen.</summary>
    public static SettingsSnapshot Choose(SettingsSnapshot settings, GgufModel model)
    {
        ArgumentNullException.ThrowIfNull(settings);
        ArgumentNullException.ThrowIfNull(model);
        return ServiceFor(model) == TranscriptionProvider.Parakeet
            ? settings with { TranscriptionProvider = TranscriptionProvider.Parakeet, ParakeetVariant = model.Id }
            : settings with { TranscriptionProvider = TranscriptionProvider.Gguf, GgufModelId = model.Id };
    }

    /// <summary>A model's download size, as Settings says it: "740 MB", "2.4 GB".</summary>
    public static string SizeLabel(GgufModel model)
    {
        ArgumentNullException.ThrowIfNull(model);
        return model.Bytes >= 1_000_000_000
            ? string.Create(CultureInfo.CurrentCulture, $"{model.Bytes / 1e9:0.0} GB")
            : string.Create(CultureInfo.CurrentCulture, $"{model.Bytes / 1e6:0} MB");
    }

    /// <summary>Whether a change of settings means another model, or another device for it.</summary>
    public static bool LoadsDifferently(SettingsSnapshot before, SettingsSnapshot after)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        return (before.TranscriptionProvider, before.ParakeetVariant, before.GgufModelId, before.LocalDevice, before.DictationLanguage)
            != (after.TranscriptionProvider, after.ParakeetVariant, after.GgufModelId, after.LocalDevice, after.DictationLanguage)
            || !before.SpokenLanguageCodes.SequenceEqual(after.SpokenLanguageCodes, StringComparer.Ordinal);
    }

    /// <summary>The languages the user speaks that <paramref name="model"/> has never heard, so Settings can say it before a dictation does.</summary>
    public static IReadOnlyList<SpokenLanguage> Unheard(GgufModel model, SpokenLanguages spoken)
    {
        ArgumentNullException.ThrowIfNull(spoken);
        return
        [
            .. SpokenLanguages.Catalog.Where(language =>
                spoken.Codes.Contains(language.Code, StringComparer.Ordinal)
                && !Supports(model, language.Code)
                && !Supports(model, DictationLanguages.Canonical(language.Code))),
        ];
    }

    /// <summary>Whether the model transcribes <paramref name="language"/> (<see cref="DictationLanguages.Auto"/>: whether it can tell by itself).</summary>
    public static bool Supports(GgufModel model, string language)
    {
        ArgumentNullException.ThrowIfNull(model);
        return language == DictationLanguages.Auto
            ? DetectsLanguage(model)
            : model.Languages.Count == 0 || model.Languages.Contains(language, StringComparer.Ordinal);
    }

    /// <summary>
    /// The language to tell the model, or null to let it hear for itself.
    /// Parakeet's, GigaAM's and Granite's heads take no hint (Hex's
    /// <c>definitions.rs</c>, read 2026-11-23). A model that cannot detect the
    /// language is told Windows' own if it knows it, else its first.
    /// </summary>
    /// <param name="model">The model.</param>
    /// <param name="language">The language in use, or <see cref="DictationLanguages.Auto"/>.</param>
    /// <param name="systemLanguage">Windows' language, as a code.</param>
    public static string? LanguageHint(GgufModel model, string language, string systemLanguage)
    {
        ArgumentNullException.ThrowIfNull(model);
        if (model.Architecture is "parakeet" or "gigaam" or "granite_speech5_ctc")
        {
            return null;
        }
        if (language != DictationLanguages.Auto && Supports(model, language))
        {
            // Whisper's code for Filipino.
            return model.Architecture == "whisper" && language == "fil" ? "tl" : language;
        }
        if (DetectsLanguage(model))
        {
            return null;
        }
        var system = DictationLanguages.Resolve(null, systemLanguage);
        return Supports(model, system) ? system : model.Languages[0];
    }

    /// <summary>A fine-tune for one language, and Cohere, cannot tell languages apart.</summary>
    private static bool DetectsLanguage(GgufModel model) => model.Architecture switch
    {
        "cohere_asr" or "gigaam" => false,
        _ => model.Languages.Count == 0 || model.Languages.Except(["nb", "nn"], StringComparer.Ordinal).Count() > 1,
    };
}
