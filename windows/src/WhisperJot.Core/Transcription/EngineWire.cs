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

using System.Text.Json;
using System.Text.Json.Serialization;

namespace WhisperJot.Core.Transcription;

// The JSON parts the non-Gemini engines send inside their multipart bodies.
// Properties are declared in sorted order, the order the macOS engines write
// them (JSONSerialization with .sortedKeys); shared/vectors/microsoft.json and
// meta-muse.json pin the content.

/// <summary>Azure's <c>definition</c> part (TranscribeDefinition).</summary>
internal sealed record MicrosoftDefinition(
    [property: JsonPropertyName("enhancedMode")] MicrosoftEnhancedMode EnhancedMode,
    [property: JsonPropertyName("phraseList")] MicrosoftPhraseList? PhraseList,
    [property: JsonPropertyName("profanityFilterMode")] string ProfanityFilterMode);

internal sealed record MicrosoftEnhancedMode(
    [property: JsonPropertyName("enabled")] bool Enabled,
    [property: JsonPropertyName("model")] string Model,
    [property: JsonPropertyName("modelOptions")] MicrosoftModelOptions ModelOptions);

internal sealed record MicrosoftModelOptions(
    [property: JsonPropertyName("transcribeStyle")] string TranscribeStyle);

internal sealed record MicrosoftPhraseList(
    [property: JsonPropertyName("phrases")] IReadOnlyList<string> Phrases);

/// <summary>Meta's <c>request</c> part: the realtime handshake's settings, minus authorization.</summary>
internal sealed record MetaTranscribeRequest(
    [property: JsonPropertyName("audioEncoding")] string AudioEncoding,
    [property: JsonPropertyName("keywords")] IReadOnlyList<string>? Keywords,
    [property: JsonPropertyName("mode")] string Mode,
    [property: JsonPropertyName("model")] string Model);

[JsonSourceGenerationOptions(DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull)]
[JsonSerializable(typeof(MicrosoftDefinition))]
[JsonSerializable(typeof(MetaTranscribeRequest))]
internal sealed partial class EngineJsonContext : JsonSerializerContext;

/// <summary>Lenient reads of vendor JSON: a body that is not what we expect is data, never an exception.</summary>
internal static class EngineJson
{
    /// <summary>The body as a document, or null when it is not JSON.</summary>
    public static JsonDocument? Parse(ReadOnlySpan<byte> body)
    {
        try
        {
            // JsonDocument.Parse requires one complete JSON value (.NET 10 reference, 2026-12-27).
            return JsonDocument.Parse(body.ToArray());
        }
        catch (JsonException)
        {
            return null;
        }
    }

    /// <summary>The string property <paramref name="name"/>, or null when absent or not a string.</summary>
    public static string? String(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object
        && element.TryGetProperty(name, out var value)
        && value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;

    /// <summary>
    /// The top-level string <paramref name="name"/> of a 200 body. Missing is
    /// not silence: it throws a retryable failure, while an empty string is a
    /// real (silent) answer.
    /// </summary>
    public static string RequiredString(ReadOnlySpan<byte> body, string name)
    {
        using var document = Parse(body);
        return (document is null ? null : String(document.RootElement, name)) ?? throw Unparseable();
    }

    /// <summary>The failure for a 200 body that is not the documented shape.</summary>
    public static TranscriptionException Unparseable() =>
        new(TranscriptionErrorKind.Network, "unparseable transcribe response");
}
