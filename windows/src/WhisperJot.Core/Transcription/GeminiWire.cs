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
// two surfaces mix conventions: generateContent is camelCase, while
// interactions is snake_case throughout.
// GeminiClientTests pins the serialized bodies.

/// <summary>POST v1beta/interactions: audio in, transcript out.</summary>
/// <remarks>
/// <c>continuation_token</c> is a top-level request field, "passed back unchanged
/// in CreateInteraction" (api-reference/interactions-api, read 2026-11-05). It is
/// omitted on a first request, so those bodies stay byte-identical to the ones
/// GeminiClientTests pins.
/// </remarks>
internal sealed record InteractionsRequest(
    [property: JsonPropertyName("model")] string Model,
    [property: JsonPropertyName("input")] IReadOnlyList<InteractionsAudioInput> Input,
    [property: JsonPropertyName("generation_config")] InteractionsGenerationConfig? GenerationConfig,
    [property: JsonPropertyName("continuation_token")] string? ContinuationToken = null,
    [property: JsonPropertyName("store")] bool Store = false);

// System.Text.Json writes byte memory directly as base64 (Microsoft Learn,
// .NET 8 runtime changes, checked 2026-12-30). A string would escape each +.
internal sealed record InteractionsAudioInput(
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("mime_type")] string MimeType,
    [property: JsonPropertyName("data")] ReadOnlyMemory<byte> Data);

internal sealed record InteractionsGenerationConfig(
    [property: JsonPropertyName("transcription_config")] TranscriptionConfig TranscriptionConfig);

/// <summary>
/// The only transcription config the app ever builds. <c>language_codes</c> is
/// never sent in smart mode: verified 2026-08-20,
/// <c>{"mode":"smart","language_codes":["en-US"]}</c> returns verbatim output with
/// HTTP 200 and no error, silently disabling smart mode. The published example
/// pairs them, which is how that would ship. Word for word there is nothing to
/// disable, and the field is a documented hint: an array of BCP-47 codes
/// (docs/transcribe, read 2026-12-25).
/// </summary>
internal sealed record TranscriptionConfig(
    [property: JsonPropertyName("mode")] string? Mode,
    [property: JsonPropertyName("custom_vocabulary")] IReadOnlyList<string>? CustomVocabulary,
    [property: JsonPropertyName("language_codes")] IReadOnlyList<string>? LanguageCodes = null);

/// <summary>POST v1beta/models/{model}:generateContent.</summary>
internal sealed record GenerateContentRequest(
    [property: JsonPropertyName("contents")] IReadOnlyList<GeminiContent> Contents,
    [property: JsonPropertyName("generationConfig")] GeminiGenerationConfig GenerationConfig);

internal sealed record GeminiContent(
    [property: JsonPropertyName("role")] string Role,
    [property: JsonPropertyName("parts")] IReadOnlyList<GeminiPart> Parts);

internal sealed record GeminiPart(
    [property: JsonPropertyName("text")] string Text);

internal sealed record GeminiGenerationConfig(
    [property: JsonPropertyName("temperature")] int? Temperature,
    [property: JsonPropertyName("thinkingConfig")] ThinkingConfig? ThinkingConfig = null);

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
