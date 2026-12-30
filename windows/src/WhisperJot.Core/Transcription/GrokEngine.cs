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

using System.Globalization;
using System.Text.Json;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.Network;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// xAI's Grok Voice Transcribe 2.0, <c>POST https://api.x.ai/v1/stt</c>: form
/// fields, error mapping and response parsing, as pure functions. From the
/// speech-to-text guide as of 2026-10-21 (Bearer auth; <c>file</c> after every
/// other field; filler_words defaults to false; keyterm repeated, at most 100
/// of up to 50 characters; FLAC among the auto-detected containers; 400, 401,
/// 413, 429, 502, 503), and the API reference's <c>GET /v1/api-key</c>. An
/// invalid key is 400, not 401, as measured on macOS. Pinned by shared/vectors/xai.json.
/// </summary>
public static class GrokApi
{
    /// <summary>The API host.</summary>
    public static readonly Uri Host = new("https://api.x.ai");

    /// <summary>The model used unless one is pinned in Settings → Advanced.</summary>
    public const string DefaultModel = "grok-voice-transcribe-2.0";

    /// <summary>The documented keyterm cap.</summary>
    public const int MaxKeyterms = 100;

    private const int MaxKeytermLength = 50;

    private static readonly string[] KeyFlags = ["api_key_blocked", "api_key_disabled", "team_blocked"];

    /// <summary>The keyterms the API accepts, up to <see cref="MaxKeyterms"/>. Lengths count user-perceived characters.</summary>
    public static IReadOnlyList<string> Keyterms(IReadOnlyList<string> keywords) =>
        [.. keywords.Where(k => new StringInfo(k).LengthInTextElements <= MaxKeytermLength).Take(MaxKeyterms)];

    /// <summary>
    /// The form fields, in order; the caller appends <c>file</c> LAST, since
    /// "fields sent after file may be ignored". <c>filler_words</c> follows
    /// Smart transcription: off (the API's default) drops "uh"/"um".
    /// <c>language</c> is added from Settings when there is one language
    /// (<see cref="SpokenLanguages.HintFields"/>).
    /// </summary>
    public static IReadOnlyList<(string Name, string Value)> FormFields(string model, IReadOnlyList<string> keywords, bool clean) =>
        [("model", model), ("filler_words", clean ? "false" : "true"), .. Keyterms(keywords).Select(k => ("keyterm", k))];

    /// <summary>Non-200 reply → failure class. A 400 is read for a key problem before it is called a bad request.</summary>
    public static TranscriptionException HttpError(int status, ReadOnlySpan<byte> body, string model)
    {
        var message = Multipart.ErrorMessage(body);
        return status switch
        {
            401 or 403 => new TranscriptionException(TranscriptionErrorKind.Auth),
            400 when message is not null && IsKeyProblem(message) => new TranscriptionException(TranscriptionErrorKind.Auth),
            400 or 413 or 415 or 422 => new TranscriptionException(TranscriptionErrorKind.BadRequest, message ?? $"http_{status}"),
            404 => new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, message, model),
            429 => new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient),
            >= 500 and <= 599 => new TranscriptionException(TranscriptionErrorKind.Network, $"http_{status}"),
            _ => new TranscriptionException(TranscriptionErrorKind.Network, message ?? $"http_{status}"),
        };
    }

    /// <summary>The <c>text</c> of a transcription response.</summary>
    public static string ExtractText(ReadOnlySpan<byte> body) => EngineJson.RequiredString(body, "text");

    /// <summary>
    /// The 200 answer of <c>GET /v1/api-key</c>: a key that is blocked or
    /// disabled still answers 200, and is still no good.
    /// </summary>
    internal static KeyCheck KeyInfoCheck(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is { ValueKind: JsonValueKind.Object } root)
        {
            foreach (var flag in KeyFlags)
            {
                if (root.TryGetProperty(flag, out var value) && value.ValueKind == JsonValueKind.True)
                {
                    return new KeyCheck.Rejected($"This key is {flag.Replace('_', ' ')}");
                }
            }
        }
        return new KeyCheck.Valid();
    }

    private static bool IsKeyProblem(string message) =>
        message.Contains("api key", StringComparison.OrdinalIgnoreCase)
        || message.Contains("credentials", StringComparison.OrdinalIgnoreCase);
}

/// <summary>Grok Voice Transcribe for a recording, over <c>POST /v1/stt</c>.</summary>
public sealed class GrokEngine : ITranscriptionEngine
{
    private readonly EngineHttp _http;
    private readonly Func<bool> _clean;
    private readonly Func<string?> _modelOverride;
    private readonly Func<SpokenLanguages> _languages;

    /// <summary>Creates the engine.</summary>
    /// <param name="http">A shared client with an infinite timeout.</param>
    /// <param name="apiKey">Reads the key at request time.</param>
    /// <param name="clean">Whether Smart transcription is on, read per request.</param>
    /// <param name="modelOverride">The model pinned in Settings → Advanced, read per request; blank or malformed means the default.</param>
    /// <param name="time">The clock for deadlines.</param>
    /// <param name="logger">Where log lines go.</param>
    /// <param name="network">What the OS says about connectivity, for telling an outage from a host that does not resolve.</param>
    /// <param name="languages">The languages the user dictates in, read per request; null for none chosen.</param>
    public GrokEngine(
        HttpClient http,
        Func<string?> apiKey,
        Func<bool> clean,
        Func<string?>? modelOverride = null,
        TimeProvider? time = null,
        ILogger<GrokEngine>? logger = null,
        INetworkReachability? network = null,
        Func<SpokenLanguages>? languages = null)
    {
        _http = new EngineHttp(http, EngineHttp.KeyHeader("Authorization", apiKey, "Bearer "), time, logger, network);
        _clean = clean;
        _modelOverride = modelOverride ?? (() => null);
        _languages = languages ?? (() => SpokenLanguages.Automatic);
    }

    private GrokEngine(GrokEngine source, TranscriptionSelection? selection)
    {
        _http = source._http.ForRequest(selection);
        var model = selection?.ModelId ?? source.ModelId;
        _modelOverride = () => model;
        var languages = selection?.Policy.Languages ?? source._languages();
        _languages = () => languages;
        var clean = selection is null ? source._clean() : selection.Policy.Mode == TranscriptionMode.Smart;
        _clean = () => clean;
    }

    /// <inheritdoc />
    public ITranscriptionEngine ForRequest(TranscriptionSelection? selection) => new GrokEngine(this, selection);

    /// <inheritdoc />
    public string ModelId => GeminiConfig.ResolveModel(_modelOverride(), GrokApi.DefaultModel);

    /// <summary>Sends whatever the encoder produced; the composition root picks FLAC, which the guide lists.</summary>
    public async Task<string> TranscribeAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var model = ModelId;
        var body = await SpokenLanguages.SendingAsync(_languages().HintFields(TranscriptionProvider.Xai), async hints =>
        {
            var form = new Multipart();
            foreach (var (name, value) in GrokApi.FormFields(model, keywords, _clean()).Concat(hints))
            {
                form.Field(name, value);
            }
            form.File("file", upload.FileName, upload.MimeType, upload.Data.Span);
            return await _http.PostAsync(
                    new Uri(GrokApi.Host, "v1/stt"),
                    form,
                    deadline,
                    model,
                    (status, data) => GrokApi.HttpError(status, data, model),
                    cancellationToken)
                .ConfigureAwait(false);
        }).ConfigureAwait(false);
        return GrokApi.ExtractText(body);
    }

    /// <summary>Checks <c>GET /v1/api-key</c>: 200 with the key's state, 400 for an invalid key, 401 for none.</summary>
    public async Task<KeyCheck> ValidateKeyAsync(CancellationToken cancellationToken)
    {
        var reply = await _http.GetAsync(new Uri(GrokApi.Host, "v1/api-key"), cancellationToken).ConfigureAwait(false);
        return reply switch
        {
            null => new KeyCheck.Unreachable(),
            ({ } body, 200) => GrokApi.KeyInfoCheck(body),
            { Status: var status } when KeyCheck.SaysNothing(status) => new KeyCheck.Unreachable(),
            var (body, _) => new KeyCheck.Rejected(Multipart.ErrorMessage(body)),
        };
    }
}
