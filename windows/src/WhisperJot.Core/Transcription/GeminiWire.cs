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

using System.Text.Json.Serialization;

namespace WhisperJot.Core.Transcription;

// Request bodies for the Gemini API, from the API reference and the shapes the
// macOS client was probed with (2026-08-20). Every name is explicit because the
// two surfaces mix conventions: generateContent is camelCase except for
// inline_data/mime_type, while interactions is snake_case throughout.
// shared/vectors/gemini-requests.json pins the serialized bodies.

/// <summary>POST v1beta/interactions: audio in, transcript out.</summary>
/// <remarks>
/// <c>continuation_token</c> is a top-level request field, "passed back unchanged
/// in CreateInteraction" (api-reference/interactions-api, read 2026-11-05). It is
/// omitted on a first request, so those bodies stay byte-identical to the ones
/// shared/vectors/gemini-requests.json pins.
/// </remarks>
internal sealed record InteractionsRequest(
    [property: JsonPropertyName("model")] string Model,
    [property: JsonPropertyName("input")] IReadOnlyList<InteractionsAudioInput> Input,
    [property: JsonPropertyName("generation_config")] InteractionsGenerationConfig? GenerationConfig,
    [property: JsonPropertyName("continuation_token")] string? ContinuationToken = null);

internal sealed record InteractionsAudioInput(
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("mime_type")] string MimeType,
    [property: JsonPropertyName("data")] string Data);

internal sealed record InteractionsGenerationConfig(
    [property: JsonPropertyName("transcription_config")] TranscriptionConfig TranscriptionConfig);

/// <summary>
/// The only transcription config the app ever builds. It has NO language field
/// on purpose: verified 2026-08-20, <c>{"mode":"smart","language_codes":["en-US"]}</c>
/// returns verbatim output with HTTP 200 and no error, silently disabling smart
/// mode. The published example pairs them, which is how that would ship.
/// </summary>
internal sealed record TranscriptionConfig(
    [property: JsonPropertyName("mode")] string? Mode,
    [property: JsonPropertyName("custom_vocabulary")] IReadOnlyList<string>? CustomVocabulary);

/// <summary>POST v1beta/models/{model}:generateContent.</summary>
internal sealed record GenerateContentRequest(
    [property: JsonPropertyName("contents")] IReadOnlyList<GeminiContent> Contents,
    [property: JsonPropertyName("generationConfig")] GeminiGenerationConfig GenerationConfig);

internal sealed record GeminiContent(
    [property: JsonPropertyName("role")] string Role,
    [property: JsonPropertyName("parts")] IReadOnlyList<GeminiPart> Parts);

internal sealed record GeminiPart(
    [property: JsonPropertyName("inline_data")] GeminiInlineData? InlineData = null,
    [property: JsonPropertyName("text")] string? Text = null);

internal sealed record GeminiInlineData(
    [property: JsonPropertyName("mime_type")] string MimeType,
    [property: JsonPropertyName("data")] string Data);

internal sealed record GeminiGenerationConfig(
    [property: JsonPropertyName("temperature")] int Temperature,
    [property: JsonPropertyName("audioTranscriptionConfig")] AudioTranscriptionConfig? AudioTranscriptionConfig = null,
    [property: JsonPropertyName("thinkingConfig")] ThinkingConfig? ThinkingConfig = null);

/// <summary>
/// For the legacy transcribe call. <c>wordTimestamp</c> MUST be true or the
/// transcript comes back empty; it is mutually exclusive with <c>mode</c>
/// (400 together), which this endpoint ignores anyway.
/// </summary>
internal sealed record AudioTranscriptionConfig(
    [property: JsonPropertyName("wordTimestamp")] bool WordTimestamp,
    [property: JsonPropertyName("diarization")] bool Diarization,
    [property: JsonPropertyName("customVocabulary")] IReadOnlyList<string>? CustomVocabulary);

/// <summary>
/// The thinking knob differs by model generation (probed live): gemini-2.x takes
/// <c>thinkingBudget: 0</c>; gemini-3.x and later take <c>thinkingLevel: "low"</c>
/// and reject a budget.
/// </summary>
internal sealed record ThinkingConfig(
    [property: JsonPropertyName("thinkingBudget")] int? ThinkingBudget = null,
    [property: JsonPropertyName("thinkingLevel")] string? ThinkingLevel = null);

[JsonSourceGenerationOptions(DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull)]
[JsonSerializable(typeof(InteractionsRequest))]
[JsonSerializable(typeof(GenerateContentRequest))]
internal sealed partial class GeminiJsonContext : JsonSerializerContext;
