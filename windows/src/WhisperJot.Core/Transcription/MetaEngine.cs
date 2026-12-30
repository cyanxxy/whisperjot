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
/// Meta's Muse Voice Transcribe on the Meta Model API, the file endpoint
/// <c>POST https://api.meta.ai/v1/asr/transcribe</c>: request settings, error
/// mapping and response parsing, as pure functions. From the speech-to-text
/// guide, "Retrieve a model" and the error-handling guide as of 2026-10-21
/// (Bearer auth; a <c>request</c> JSON part and an <c>audio</c> WAV part;
/// mono 16-bit PCM at 16 or 24 kHz, 32 MB, 10 minutes; Accept
/// application/json for one buffered answer; 400, 402, 406, 413, 429, 500).
/// Pinned by shared/vectors/meta-muse.json.
/// </summary>
public static class MetaApi
{
    /// <summary>The API host.</summary>
    public static readonly Uri Host = new("https://api.meta.ai");

    /// <summary>The model used unless one is pinned in Settings → Advanced.</summary>
    public const string DefaultModel = "muse-voice-transcribe-1.0";

    /// <summary>
    /// The <c>request</c> part. <c>PUSH_TO_TALK</c> matches a dictation: one
    /// turn, delimited by the end of the audio, so the server never splits a
    /// pause. <c>languageBias</c> omitted is automatic detection with
    /// code-switching, the same choice as on Gemini.
    /// </summary>
    public static string RequestSettings(string model, IReadOnlyList<string> keywords) =>
        JsonSerializer.Serialize(
            new MetaTranscribeRequest("WAV", keywords.Count > 0 ? keywords : null, "PUSH_TO_TALK", model),
            EngineJsonContext.Default.MetaTranscribeRequest);

    /// <summary>Non-200 reply → failure class.</summary>
    public static TranscriptionException HttpError(int status, ReadOnlySpan<byte> body, string model)
    {
        var message = ErrorMessage(body);
        return status switch
        {
            401 or 403 => new TranscriptionException(TranscriptionErrorKind.Auth),
            400 when message is not null && IsKeyProblem(message) => new TranscriptionException(TranscriptionErrorKind.Auth),
            // Insufficient balance or no billing set up: does not clear by waiting.
            402 => new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily),
            // Unsupported media and unprocessable content are request errors
            // (RFC 9110 §§15.5.16, 15.5.21, checked 2026-12-27).
            400 or 406 or 413 or 415 or 422 => new TranscriptionException(TranscriptionErrorKind.BadRequest, message ?? $"http_{status}"),
            404 => new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, message, model),
            // Concurrency and per-hour session caps, both of which clear on their own.
            429 => new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient),
            >= 500 and <= 599 => new TranscriptionException(TranscriptionErrorKind.Network, $"http_{status}"),
            _ => new TranscriptionException(TranscriptionErrorKind.Network, message ?? $"http_{status}"),
        };
    }

    /// <summary>
    /// The <c>transcript</c> of a TranscribeResponse. It is required by the
    /// schema; an empty one is a real answer (silence), not an error.
    /// </summary>
    public static string ExtractTranscript(ReadOnlySpan<byte> body) => EngineJson.RequiredString(body, "transcript");

    /// <summary>
    /// The message from <c>{"error":{"message"}}</c>, <c>{"message"}</c> or
    /// <c>{"error":"…"}</c>: the guide nests it, but a bare one is accepted too.
    /// </summary>
    internal static string? ErrorMessage(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root)
        {
            return null;
        }
        if (root.TryGetProperty("error", out var error) && EngineJson.String(error, "message") is { } nested)
        {
            return nested;
        }
        return EngineJson.String(root, "message") ?? EngineJson.String(root, "error");
    }

    private static bool IsKeyProblem(string message) =>
        message.Contains("api key", StringComparison.OrdinalIgnoreCase)
        || message.Contains("access token", StringComparison.OrdinalIgnoreCase)
        || message.Contains("authorization", StringComparison.OrdinalIgnoreCase);
}

/// <summary>Muse Voice Transcribe for a recording, over <c>POST /v1/asr/transcribe</c>.</summary>
public sealed class MetaEngine : ITranscriptionEngine
{
    private readonly EngineHttp _http;
    private readonly Func<string?> _modelOverride;

    /// <summary>Creates the engine.</summary>
    /// <param name="http">A shared client with an infinite timeout.</param>
    /// <param name="apiKey">Reads the key at request time.</param>
    /// <param name="modelOverride">The model pinned in Settings → Advanced, read per request; blank or malformed means the default.</param>
    /// <param name="time">The clock for deadlines.</param>
    /// <param name="logger">Where log lines go.</param>
    /// <param name="network">What the OS says about connectivity, for telling an outage from a host that does not resolve.</param>
    public MetaEngine(
        HttpClient http,
        Func<string?> apiKey,
        Func<string?>? modelOverride = null,
        TimeProvider? time = null,
        ILogger<MetaEngine>? logger = null,
        INetworkReachability? network = null)
    {
        _http = new EngineHttp(http, EngineHttp.KeyHeader("Authorization", apiKey, "Bearer "), time, logger, network);
        _modelOverride = modelOverride ?? (() => null);
    }

    private MetaEngine(MetaEngine source, TranscriptionSelection? selection)
    {
        _http = source._http.ForRequest(selection);
        var model = selection?.ModelId ?? source.ModelId;
        _modelOverride = () => model;
    }

    /// <inheritdoc />
    public ITranscriptionEngine ForRequest(TranscriptionSelection? selection) => new MetaEngine(this, selection);

    /// <inheritdoc />
    public string ModelId => GeminiConfig.ResolveModel(_modelOverride(), MetaApi.DefaultModel);

    /// <summary>
    /// Sends the WAV the composition root encodes: the only container the
    /// endpoint takes, and the master's 16 kHz mono PCM16 is one of its two rates.
    /// </summary>
    public async Task<string> TranscribeAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var model = ModelId;
        // Meta's limits are 10 minutes and 32 MB, and 10 minutes is exactly F20's
        // recording cap — the trailing-speech capture can tip a capped recording
        // just past it. Checked before the upload: the whole WAV used to go out,
        // be refused, and then (because the Dictionary fails open on a 400) go
        // out a second time keyword-free before failing.
        AudioLimits.CheckDuration(AudioLimits.Pcm16Duration(upload.Data.Length), TranscriptionProvider.Meta);
        AudioLimits.CheckUpload(upload.Data.Length, TranscriptionProvider.Meta);

        var form = new Multipart();
        form.Field("request", MetaApi.RequestSettings(model, keywords), "application/json");
        form.File("audio", upload.FileName, upload.MimeType, upload.Data.Span);
        var body = await _http.PostAsync(
                new Uri(MetaApi.Host, "v1/asr/transcribe"),
                form,
                deadline,
                model,
                (status, data) => MetaApi.HttpError(status, data, model),
                cancellationToken)
            .ConfigureAwait(false);
        return MetaApi.ExtractTranscript(body);
    }

    /// <summary>
    /// Checks the model resource, which needs the key but costs nothing; 200
    /// means the key works AND can use the model.
    /// </summary>
    public async Task<KeyCheck> ValidateKeyAsync(CancellationToken cancellationToken)
    {
        var model = ModelId;
        var reply = await _http.GetAsync(new Uri(MetaApi.Host, $"v1/models/{model}"), cancellationToken).ConfigureAwait(false);
        return reply switch
        {
            null => new KeyCheck.Unreachable(),
            { Status: 200 } => new KeyCheck.Valid(),
            { Status: var status } when KeyCheck.SaysNothing(status) => new KeyCheck.Unreachable(),
            ({ } body, 404) => new KeyCheck.Rejected(
                $"This key can't use {model}" + (MetaApi.ErrorMessage(body) is { } message ? $" — {message}" : string.Empty)),
            var (body, _) => new KeyCheck.Rejected(MetaApi.ErrorMessage(body)),
        };
    }
}
