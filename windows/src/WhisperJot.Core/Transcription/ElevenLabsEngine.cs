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

using System.Buffers;
using System.Globalization;
using System.Text.Json;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.Network;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// ElevenLabs Scribe v3, <c>POST https://api.elevenlabs.io/v1/speech-to-text</c>:
/// form fields, error mapping and response parsing, as pure functions. From the
/// "Create transcript" reference and errors guide as of 2026-12-04 (`scribe_v3`
/// superseded `scribe_v2` on 2026-11-10; xi-api-key; tag_audio_events defaults
/// to true and timestamps_granularity to word; keyterm caps; 402
/// insufficient_credits). Pinned by shared/vectors/elevenlabs.json.
/// </summary>
public static class ElevenLabsApi
{
    /// <summary>The API host.</summary>
    public static readonly Uri Host = new("https://api.elevenlabs.io");

    /// <summary>The model used unless one is pinned in Settings → Advanced.</summary>
    public const string DefaultModel = "scribe_v3";

    /// <summary>
    /// Past 100 keyterms a request bills at least 20 seconds, which for a
    /// three-second dictation is a sevenfold price. The documented hard caps
    /// are 1,000 terms, at most 50 characters, at most five words.
    /// </summary>
    public const int MaxKeyterms = 100;

    /// <summary>
    /// "At most 50 characters" is inclusive, so a 50-character keyterm is legal —
    /// <c>&lt; 50</c> dropped it. GrokEngine already used the inclusive bound for
    /// the same documented rule.
    /// </summary>
    public const int MaxKeytermLength = 50;

    private static readonly SearchValues<char> Forbidden = SearchValues.Create("<>{}[]\\");

    /// <summary>The keyterms the API accepts, up to <see cref="MaxKeyterms"/>. Lengths count user-perceived characters.</summary>
    public static IReadOnlyList<string> Keyterms(IReadOnlyList<string> keywords) =>
        [.. keywords
            .Where(k => new StringInfo(k).LengthInTextElements <= MaxKeytermLength
                && k.Split(' ', StringSplitOptions.RemoveEmptyEntries).Length <= 5
                && !k.AsSpan().ContainsAny(Forbidden))
            .Take(MaxKeyterms)];

    /// <summary>
    /// The form fields before the file. Audio-event tags ("(laughter)") and
    /// timestamps are switched off: a dictation is the words alone.
    /// <c>no_verbatim</c> (no fillers, no false starts) follows Smart
    /// transcription. <c>language_code</c> is added from Settings when there is
    /// one language (<see cref="SpokenLanguages.HintFields"/>).
    /// </summary>
    public static IReadOnlyList<(string Name, string Value)> FormFields(string model, IReadOnlyList<string> keywords, bool clean) =>
        [
            ("model_id", model),
            ("tag_audio_events", "false"),
            ("timestamps_granularity", "none"),
            ("no_verbatim", clean ? "true" : "false"),
            .. Keyterms(keywords).Select(k => ("keyterms", k)),
        ];

    /// <summary>Non-200 reply → failure class.</summary>
    public static TranscriptionException HttpError(int status, ReadOnlySpan<byte> body, string model)
    {
        var message = Multipart.ErrorMessage(body) ?? ValidationMessage(body);
        return status switch
        {
            // 403 is a key without the speech-to-text permission.
            401 or 403 => new TranscriptionException(TranscriptionErrorKind.Auth),
            400 or 413 or 415 or 422 => new TranscriptionException(TranscriptionErrorKind.BadRequest, message ?? $"http_{status}"),
            // insufficient_credits: does not clear by waiting a minute.
            402 => new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily),
            404 => new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, message, model),
            429 => new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient),
            >= 500 and <= 599 => new TranscriptionException(TranscriptionErrorKind.Network, $"http_{status}"),
            _ => new TranscriptionException(TranscriptionErrorKind.Network, message ?? $"http_{status}"),
        };
    }

    /// <summary>The <c>text</c> of a transcription response.</summary>
    public static string ExtractText(ReadOnlySpan<byte> body) => EngineJson.RequiredString(body, "text");

    /// <summary>The validation shape, <c>{"detail":[{"msg":…}]}</c>: the first message.</summary>
    internal static string? ValidationMessage(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root
            || !root.TryGetProperty("detail", out var detail)
            || detail.ValueKind != JsonValueKind.Array
            || detail.EnumerateArray().Any(d => d.ValueKind != JsonValueKind.Object))
        {
            return null;
        }
        return detail.EnumerateArray().Select(d => EngineJson.String(d, "msg")).FirstOrDefault(m => m is not null);
    }
}

/// <summary>ElevenLabs Scribe over <c>POST /v1/speech-to-text</c>.</summary>
public sealed class ElevenLabsEngine : ITranscriptionEngine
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
    public ElevenLabsEngine(
        HttpClient http,
        Func<string?> apiKey,
        Func<bool> clean,
        Func<string?>? modelOverride = null,
        TimeProvider? time = null,
        ILogger<ElevenLabsEngine>? logger = null,
        INetworkReachability? network = null,
        Func<SpokenLanguages>? languages = null)
    {
        _http = new EngineHttp(http, EngineHttp.KeyHeader("xi-api-key", apiKey), time, logger, network);
        _clean = clean;
        _modelOverride = modelOverride ?? (() => null);
        _languages = languages ?? (() => SpokenLanguages.Automatic);
    }

    private ElevenLabsEngine(ElevenLabsEngine source, TranscriptionSelection? selection)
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
    public ITranscriptionEngine ForRequest(TranscriptionSelection? selection) => new ElevenLabsEngine(this, selection);

    /// <inheritdoc />
    public string ModelId => GeminiConfig.ResolveModel(_modelOverride(), ElevenLabsApi.DefaultModel);

    /// <summary>Sends whatever the encoder produced; the composition root picks FLAC ("all major audio formats").</summary>
    public async Task<string> TranscribeAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var model = ModelId;
        var body = await SpokenLanguages.SendingAsync(_languages().HintFields(TranscriptionProvider.ElevenLabs), async hints =>
        {
            var form = new Multipart();
            foreach (var (name, value) in ElevenLabsApi.FormFields(model, keywords, _clean()).Concat(hints))
            {
                form.Field(name, value);
            }
            form.File("file", upload.FileName, upload.MimeType, upload.Data.Span);
            return await _http.PostAsync(
                    new Uri(ElevenLabsApi.Host, "v1/speech-to-text"),
                    form,
                    deadline,
                    model,
                    (status, data) => ElevenLabsApi.HttpError(status, data, model),
                    cancellationToken)
                .ConfigureAwait(false);
        }).ConfigureAwait(false);
        return ElevenLabsApi.ExtractText(body);
    }

    /// <summary>
    /// Checks <c>GET /v1/user</c>: 401 for a bad key. A key restricted to
    /// speech-to-text may be refused this read with 403 while being exactly
    /// right for dictation, so 403 is accepted.
    /// </summary>
    public async Task<KeyCheck> ValidateKeyAsync(CancellationToken cancellationToken)
    {
        var reply = await _http.GetAsync(new Uri(ElevenLabsApi.Host, "v1/user"), cancellationToken).ConfigureAwait(false);
        return reply switch
        {
            null => new KeyCheck.Unreachable(),
            { Status: 200 or 403 } => new KeyCheck.Valid(),
            { Status: var status } when KeyCheck.SaysNothing(status) => new KeyCheck.Unreachable(),
            var (body, _) => new KeyCheck.Rejected(Multipart.ErrorMessage(body)),
        };
    }
}
