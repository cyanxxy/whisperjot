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

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>Why a model is put forward for a language.</summary>
public enum ModelBadge
{
    /// <summary>The first choice: accurate, and fast enough to dictate with.</summary>
    Recommended,
    /// <summary>Quicker than the first choice, and less accurate.</summary>
    Fastest,
    /// <summary>More accurate than the first choice, and bigger or slower.</summary>
    MostAccurate,
    /// <summary>Takes the Dictionary's words while it listens, not only after.</summary>
    UsesDictionary,
}

/// <summary>A model put forward for a language.</summary>
/// <param name="Model">The model.</param>
/// <param name="Badge">Why.</param>
public sealed record ModelAdvice(GgufModel Model, ModelBadge Badge);

/// <summary>
/// Which on-device models suit a language, best first.
/// </summary>
/// <remarks>
/// Hex's table (<c>anomalyco/hex</c>, <c>transcription/models.rs</c>,
/// <c>choices_for_runtime</c> at ae1cdf7, MIT, read 2026-11-23), which they
/// measured on FLEURS with these very files.
/// </remarks>
public static class LocalModelAdvice
{
    /// <summary>The models for <paramref name="language"/>: exactly one recommended, and it comes first.</summary>
    public static IReadOnlyList<ModelAdvice> For(string language) => language switch
    {
        DictationLanguages.Auto => [Best(Whisper), new(Qwen, ModelBadge.Fastest)],
        "en" => [Best(ParakeetModel.UnifiedEnglish), new(LocalModels.CohereTranscribe, ModelBadge.MostAccurate), Vocabulary],
        "zh" => [Best(Qwen), new(SenseVoice, ModelBadge.Fastest), Vocabulary],
        "yue" or "ko" => [Best(Qwen), Vocabulary],
        "ja" => [Best(Whisper), new(SenseVoice, ModelBadge.Fastest)],
        "el" => [Best(LocalModels.CohereTranscribe), Vocabulary],
        "fi" or "da" => [Best(Whisper), new(ParakeetModel.V3, ModelBadge.Fastest)],
        "mt" => [Best(ParakeetModel.V3), new(Whisper, ModelBadge.UsesDictionary)],
        "ar" => [Best(Whisper), new(LocalModels.CohereTranscribe, ModelBadge.MostAccurate)],
        "he" => [Best(Catalog("ivrit_whisper_large_v3_turbo")), Vocabulary],
        "ru" => [Best(Catalog("gigaam_v3")), Vocabulary],
        "no" => [Best(Catalog("nb_whisper_medium")), Vocabulary],
        "sv" => [Best(LocalModels.KbWhisperMedium), new(ParakeetModel.V3, ModelBadge.Fastest), Vocabulary],
        "vi" => [Best(Qwen), new(LocalModels.CohereTranscribe, ModelBadge.MostAccurate), Vocabulary],
        "tr" or "ms" or "fil" or "fa" or "mk" => [Best(Whisper)],
        _ when ParakeetModel.Languages.Contains(language, StringComparer.Ordinal) => [Best(ParakeetModel.V3), Vocabulary],
        _ when Qwen.Languages.Contains(language, StringComparer.Ordinal) => [Best(Qwen), Vocabulary],
        _ => [Best(Whisper)],
    };

    /// <summary>Every model in the picker's order: those put forward, then the others that know the language, then the rest.</summary>
    /// <param name="language">The language in use.</param>
    /// <param name="imported">The files the user imported, which go last.</param>
    public static IReadOnlyList<(GgufModel Model, ModelBadge? Badge)> Picker(string language, IReadOnlyList<GgufModel> imported)
    {
        var advised = For(language);
        var others = LocalModels.BuiltIn.Where(model => advised.All(advice => advice.Model.Id != model.Id)).ToList();
        return
        [
            .. advised.Select(advice => (advice.Model, (ModelBadge?)advice.Badge)),
            .. others.Where(model => LocalModels.Supports(model, language)).Select(model => (model, (ModelBadge?)null)),
            .. others.Where(model => !LocalModels.Supports(model, language)).Select(model => (model, (ModelBadge?)null)),
            .. imported.Select(model => (model, (ModelBadge?)null)),
        ];
    }

    /// <summary>What Settings writes on the badge.</summary>
    public static string Label(this ModelBadge badge) => badge switch
    {
        ModelBadge.Recommended => "Recommended",
        ModelBadge.Fastest => "Fastest",
        ModelBadge.MostAccurate => "Most accurate",
        ModelBadge.UsesDictionary => "Uses your Dictionary",
        _ => throw new ArgumentOutOfRangeException(nameof(badge), badge, null),
    };

    private static GgufModel Whisper => Catalog("whisper_large_v3_turbo");

    private static GgufModel Qwen => Catalog("qwen3_asr_06b");

    private static GgufModel SenseVoice => Catalog("sensevoice_small");

    /// <summary>Whisper reads the Dictionary as it decodes, which Parakeet cannot.</summary>
    private static ModelAdvice Vocabulary => new(Whisper, ModelBadge.UsesDictionary);

    private static ModelAdvice Best(GgufModel model) => new(model, ModelBadge.Recommended);

    private static GgufModel Catalog(string id) => GgufCatalog.All.First(model => model.Id == id);
}
