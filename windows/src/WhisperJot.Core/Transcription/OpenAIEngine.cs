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
using Microsoft.Extensions.Logging;
using WhisperJot.Core.Network;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// The OpenAI speech-to-text API: request fields, error mapping and response
/// parsing, as pure functions. Shapes follow the macOS engine (from the
/// speech-to-text guide), pinned by shared/vectors/openai-*.json.
/// </summary>
public static class OpenAIApi
{
    /// <summary>The API host.</summary>
    public static readonly Uri Host = new("https://api.openai.com");

    /// <summary>The model used unless one is pinned in Settings → Advanced.</summary>
    public const string DefaultModel = "gpt-transcribe";

    /// <summary>The 429 codes that are billing walls: they do not clear by waiting.</summary>
    private static readonly HashSet<string> BillingCodes = new(
        ["insufficient_quota", "credit_balance_exhausted", "organization_spend_limit_exceeded",
         "project_spend_limit_exceeded", "organization_usage_limit_exceeded"],
        StringComparer.Ordinal);

    /// <summary>
    /// Defensive cap, matching every other engine. The endpoint documents no
    /// keyword limit, but it does reject the WHOLE request over one bad keyword,
    /// and an unbounded Dictionary is one upload spent to learn that.
    /// </summary>
    public const int MaxKeywords = 100;

    /// <summary>A keyword that is not single-line, or holds &lt; or &gt;, rejects the WHOLE request, so those never go out.</summary>
    public static IReadOnlyList<string> Keywords(IReadOnlyList<string> keywords) =>
        [.. keywords.Where(k => k.IndexOfAny(['<', '>', '\r', '\n']) < 0).Take(MaxKeywords)];

    /// <summary>
    /// The form fields before the file. <c>json</c>, because it is the format
    /// this engine parses — not because it is the only one offered: the
    /// json-only restriction documented for <c>gpt-4o-transcribe</c>/<c>-mini</c>
    /// does not apply to <c>gpt-transcribe</c>, which also supports
    /// <c>stream=true</c> (api/reference .../transcriptions/create, read
    /// 2026-11-05). <c>temperature</c> is undocumented for it and left out.
    /// <c>languages[]</c> is added from Settings (<see cref="SpokenLanguages.HintFields"/>).
    /// </summary>
    public static IReadOnlyList<(string Name, string Value)> FormFields(string model, IReadOnlyList<string> keywords) =>
        [("model", model), ("response_format", "json"), .. Keywords(keywords).Select(k => ("keywords[]", k))];

    /// <summary>Non-200 reply → failure class.</summary>
    public static TranscriptionException HttpError(int status, ReadOnlySpan<byte> body, string model)
    {
        var (message, type, code) = ErrorInfo(body);
        return status switch
        {
            401 or 403 => new TranscriptionException(TranscriptionErrorKind.Auth),
            400 or 413 or 415 or 422 => new TranscriptionException(TranscriptionErrorKind.BadRequest, message ?? $"http_{status}"),
            404 => new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, message, model),
            429 when BillingCodes.Contains(code ?? string.Empty) || type == "insufficient_quota" =>
                new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily),
            429 => new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient),
            >= 500 and <= 599 => new TranscriptionException(TranscriptionErrorKind.Network, $"http_{status}"),
            _ => new TranscriptionException(TranscriptionErrorKind.Network, message ?? $"http_{status}"),
        };
    }

    /// <summary>The <c>text</c> of a transcription response.</summary>
    public static string ExtractText(ReadOnlySpan<byte> body) => EngineJson.RequiredString(body, "text");

    /// <summary>The <c>error</c> object's message, type and code.</summary>
    internal static (string? Message, string? Type, string? Code) ErrorInfo(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root
            || !root.TryGetProperty("error", out var error)
            || error.ValueKind != JsonValueKind.Object)
        {
            return (null, null, null);
        }
        return (EngineJson.String(error, "message"), EngineJson.String(error, "type"), EngineJson.String(error, "code"));
    }
}

/// <summary>OpenAI GPT-Transcribe over <c>POST /v1/audio/transcriptions</c>.</summary>
public sealed class OpenAIEngine : ITranscriptionEngine
{
    private readonly EngineHttp _http;
    private readonly Func<string?> _modelOverride;
    private readonly Func<SpokenLanguages> _languages;

    /// <summary>Creates the engine.</summary>
    /// <param name="http">A shared client with an infinite timeout.</param>
    /// <param name="apiKey">Reads the key at request time.</param>
    /// <param name="modelOverride">The model pinned in Settings → Advanced, read per request; blank or malformed means the default.</param>
    /// <param name="time">The clock for deadlines.</param>
    /// <param name="logger">Where log lines go.</param>
    /// <param name="network">What the OS says about connectivity, for telling an outage from a host that does not resolve.</param>
    /// <param name="languages">The languages the user dictates in, read per request; null for none chosen.</param>
    public OpenAIEngine(
        HttpClient http,
        Func<string?> apiKey,
        Func<string?>? modelOverride = null,
        TimeProvider? time = null,
        ILogger<OpenAIEngine>? logger = null,
        INetworkReachability? network = null,
        Func<SpokenLanguages>? languages = null)
    {
        _modelOverride = modelOverride ?? (() => null);
        _languages = languages ?? (() => SpokenLanguages.Automatic);
        _http = new EngineHttp(http, EngineHttp.KeyHeader("Authorization", apiKey, "Bearer "), time, logger, network);
    }

    private OpenAIEngine(OpenAIEngine source, TranscriptionSelection? selection)
    {
        _http = source._http.ForRequest(selection);
        var model = selection?.ModelId ?? source.ModelId;
        _modelOverride = () => model;
        var languages = selection?.Policy.Languages ?? source._languages();
        _languages = () => languages;
    }

    /// <inheritdoc />
    public ITranscriptionEngine ForRequest(TranscriptionSelection? selection) => new OpenAIEngine(this, selection);

    /// <inheritdoc />
    public string ModelId => GeminiConfig.ResolveModel(_modelOverride(), OpenAIApi.DefaultModel);

    /// <summary>
    /// Sends FLAC. The speech-to-text GUIDE omits flac from its format list,
    /// which is why this sent WAV; the authoritative endpoint reference lists
    /// <c>flac</c> first (api/reference .../transcriptions/create, read
    /// 2026-11-05). It matters because the 25 MB cap is spent on raw bytes: a
    /// 10-minute capped recording is 19 MB as WAV — inside the cap but with
    /// almost nothing to spare — and roughly half that as FLAC.
    /// </summary>
    public async Task<string> TranscribeAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var model = ModelId;
        // The 25 MB cap is spent on raw bytes, and a 10-minute capped recording
        // is 19 MB as WAV — inside the cap, but with almost nothing to spare.
        AudioLimits.CheckUpload(upload.Data.Length, TranscriptionProvider.OpenAI);

        var body = await SpokenLanguages.SendingAsync(_languages().HintFields(TranscriptionProvider.OpenAI), async hints =>
        {
            var form = new Multipart();
            foreach (var (name, value) in OpenAIApi.FormFields(model, keywords).Concat(hints))
            {
                form.Field(name, value);
            }
            form.File("file", upload.FileName, upload.MimeType, upload.Data.Span);
            return await _http.PostAsync(
                    new Uri(OpenAIApi.Host, "v1/audio/transcriptions"),
                    form,
                    deadline,
                    model,
                    (status, data) => OpenAIApi.HttpError(status, data, model),
                    cancellationToken)
                .ConfigureAwait(false);
        }).ConfigureAwait(false);
        return OpenAIApi.ExtractText(body);
    }

    /// <summary>Checks the model resource: 200 means the key works AND can use the model.</summary>
    public async Task<KeyCheck> ValidateKeyAsync(CancellationToken cancellationToken)
    {
        var model = ModelId;
        var reply = await _http.GetAsync(new Uri(OpenAIApi.Host, $"v1/models/{model}"), cancellationToken).ConfigureAwait(false);
        return reply switch
        {
            null => new KeyCheck.Unreachable(),
            { Status: 200 } => new KeyCheck.Valid(),
            { Status: var status } when KeyCheck.SaysNothing(status) => new KeyCheck.Unreachable(),
            { Status: 404 } => new KeyCheck.Rejected($"This key can't use {model}"),
            var (body, _) => new KeyCheck.Rejected(OpenAIApi.ErrorInfo(body).Message),
        };
    }
}
