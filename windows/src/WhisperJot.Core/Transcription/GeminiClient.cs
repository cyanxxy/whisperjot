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

using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Network;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// The Gemini API: transcription (interactions), the text cleanup call
/// (generateContent) and key checks. Every call goes through one
/// POST path with the true deadline and one status → failure mapping; that
/// mapping must never fork per endpoint, because the retry queue branches on
/// daily versus transient quota to decide between "keep queued" and "failed",
/// and two copies would drift into a data-loss bug.
/// </summary>
public sealed class GeminiClient
{
    private static readonly TimeSpan ValidateKeyTimeout = TimeSpan.FromSeconds(10);

    private readonly HttpClient _http;
    private readonly Func<string?> _apiKey;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;
    private readonly INetworkReachability? _network;

    /// <summary>Creates a client.</summary>
    /// <param name="http">A shared client with an infinite timeout; deadlines are per request.</param>
    /// <param name="apiKey">Reads the key at request time, so a key change applies immediately.</param>
    /// <param name="time">The clock for deadlines and waits.</param>
    /// <param name="logger">Where log lines go.</param>
    /// <param name="network">What the OS says about connectivity, for telling an outage from a host that does not resolve.</param>
    public GeminiClient(
        HttpClient http,
        Func<string?> apiKey,
        TimeProvider? time = null,
        ILogger<GeminiClient>? logger = null,
        INetworkReachability? network = null)
    {
        _http = http;
        _apiKey = apiKey;
        _time = time ?? TimeProvider.System;
        _logger = logger ?? (ILogger)NullLogger.Instance;
        _network = network;
    }

    internal GeminiClient ForRequest(TranscriptionSelection? selection, bool cleanup = false)
    {
        if (selection is null)
        {
            return this;
        }
        string? ReadKey()
        {
            var key = _apiKey();
            return (cleanup ? selection.CanClean() : selection.IsAuthorized())
                ? key : throw new TranscriptionException(TranscriptionErrorKind.RetryManually);
        }
        return new GeminiClient(_http, ReadKey, _time, _logger as ILogger<GeminiClient>, _network);
    }

    /// <summary>
    /// Transcription via <c>POST {endpoint}/v1beta/interactions</c>: a different
    /// surface from generateContent, with its own envelope and the model named in
    /// the body. It is the only place <see cref="TranscriptionMode.Smart"/> works.
    /// </summary>
    /// <remarks>
    /// Once any words have arrived, nothing after them can cost the user those
    /// words: a failed round (HTTP, timeout or parse), a deadline that runs out,
    /// or a server still asking to continue after the last round all return what
    /// is in hand, marked partial so History says words may be missing.
    /// </remarks>
    /// <param name="audio">The encoded recording.</param>
    /// <param name="model">The model.</param>
    /// <param name="endpoint">The configured endpoint.</param>
    /// <param name="mode">Verbatim or smart.</param>
    /// <param name="customVocabulary">Words to listen for.</param>
    /// <param name="languageCodes">The languages spoken; only sent word for word.</param>
    /// <param name="deadline">The budget for every round together.</param>
    /// <param name="cancellationToken">Cancels the request.</param>
    public async Task<EngineTranscript> TranscribeInteractionAsync(
        AudioUpload audio,
        string model,
        Uri endpoint,
        TranscriptionMode mode,
        IReadOnlyList<string> customVocabulary,
        IReadOnlyList<string> languageCodes,
        TimeSpan deadline,
        CancellationToken cancellationToken)
    {
        // Refuse before the upload rather than after it: the audio is inlined
        // base64 in the request body, and the server's rejection costs the user a
        // full upload of a recording it was never going to accept.
        AudioLimits.CheckInlineRequest(audio.Data.Length, TranscriptionProvider.Gemini);

        // A long decode can come back requires_continuation (or incomplete with a
        // token): the server has given us the first part of the transcript and is
        // waiting to be asked for the rest. Re-sending the identical request gets
        // the identical answer, so the tail would be unreachable. The input is sent
        // again with the token, since the token resumes a decode OF that audio.
        var started = _time.GetTimestamp();
        var transcript = new StringBuilder();
        string? token = null;
        bool HasWords() => !string.IsNullOrWhiteSpace(transcript.ToString());
        for (var round = 0; round <= MaxContinuations; round++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var remaining = deadline - _time.GetElapsedTime(started);
            if (remaining <= MinContinuationDeadline)
            {
                // Out of time with words in hand: they are the answer. Throwing here
                // would discard a transcript we already hold.
                TranscriptionLog.InteractionContinuationDeadline(_logger, round);
                return HasWords()
                    ? new EngineTranscript(transcript.ToString(), IsPartial: true)
                    : throw new TranscriptionException(TranscriptionErrorKind.Timeout);
            }
            GeminiResponses.InteractionResponse response;
            try
            {
                var body = BuildInteractionsBody(audio, model, mode, customVocabulary, languageCodes, token);
                if (body.Length > AudioLimits.RequestCeilingBytes(Settings.TranscriptionProvider.Gemini))
                {
                    throw AudioLimits.UnsupportedMedia();
                }
                remaining = deadline - _time.GetElapsedTime(started);
                var reply = await PostAsync(
                        "v1beta/interactions", body, endpoint, remaining, model, modelIsInPath: false, cancellationToken)
                    .ConfigureAwait(false);
                cancellationToken.ThrowIfCancellationRequested();
                response = GeminiResponses.ParseInteractionForRequest(reply, model);
            }
            catch (TranscriptionException e)
            {
                TranscriptionLog.InteractionNotUsable(_logger, model, e.Kind);
                // A failure on a CONTINUATION must not cost the user the part that
                // already arrived.
                if (HasWords())
                {
                    return new EngineTranscript(transcript.ToString(), IsPartial: true);
                }
                throw;
            }
            if (transcript.Length > 0 && response.Text.Length > 0
                && char.IsAsciiLetter(transcript[^1]) && char.IsAsciiLetter(response.Text.Normalize()[0]))
            {
                transcript.Append(' ');
            }
            transcript.Append(response.Text);
            if (response.ContinuationToken is not { } next)
            {
                return new EngineTranscript(transcript.ToString(), response.CutShort);
            }
            token = next;
        }
        // Still asked to continue after the last round: the tail is missing.
        return HasWords()
            ? new EngineTranscript(transcript.ToString(), IsPartial: true)
            : throw new TranscriptionException(TranscriptionErrorKind.Network, "interaction_continuation_exhausted");
    }

    /// <summary>
    /// How many times a single dictation may be continued. A dictation is minutes
    /// of speech, not a research task: a handful of rounds covers a genuine long
    /// decode, and the cap stops a server that always answers
    /// <c>requires_continuation</c> from looping until the deadline.
    /// </summary>
    private const int MaxContinuations = 4;

    /// <summary>Too little time left to be worth another round trip.</summary>
    private static readonly TimeSpan MinContinuationDeadline = TimeSpan.FromSeconds(2);

    /// <summary>The text-only tone pass (a flash-lite class model, thinking minimised).</summary>
    public async Task<string> CleanupAsync(string prompt, string model, Uri endpoint, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var body = BuildCleanupBody(prompt, model);
        var reply = await PostAsync($"v1beta/models/{model}:generateContent", body, endpoint, deadline, model, modelIsInPath: true, cancellationToken)
            .ConfigureAwait(false);
        var visible = GeminiResponses.ExtractText(reply);
        return string.IsNullOrWhiteSpace(visible) ? throw EngineJson.Unparseable() : visible;
    }

    /// <summary>Cheap key validation for onboarding and Settings.</summary>
    public async Task<KeyCheck> ValidateKeyAsync(Uri endpoint, CancellationToken cancellationToken)
    {
        var url = GeminiConfig.Combine(endpoint, "v1beta/models?pageSize=1");
        // Google models.list and API key setup, checked 2026-12-30. A valid
        // listing is only a key check. Never surface the endpoint's own text.
        HttpReply reply;
        try
        {
            reply = await HttpTransport.SendAsync(_http, () => Request(HttpMethod.Get, url), ValidateKeyTimeout, _time, cancellationToken, _network)
                .ConfigureAwait(false);
        }
        catch (TranscriptionException e)
        {
            return e.Kind == TranscriptionErrorKind.Auth
                ? new KeyCheck.Rejected("Enter a Gemini API key.") : new KeyCheck.Unreachable();
        }
        return reply.Status switch
        {
            200 => GeminiResponses.IsModelList(reply.Body) ? new KeyCheck.Valid() : new KeyCheck.Unreachable(),
            401 => new KeyCheck.Rejected("Check your key. A new key may take a minute to activate."),
            var status when KeyCheck.SaysNothing(status) => new KeyCheck.Unreachable(),
            _ => new KeyCheck.Rejected($"The configured Gemini endpoint refused the key check (HTTP {reply.Status})."),
        };
    }

    internal static byte[] BuildInteractionsBody(
        AudioUpload audio,
        string model,
        TranscriptionMode mode,
        IReadOnlyList<string> customVocabulary,
        IReadOnlyList<string> languageCodes,
        string? continuationToken = null)
    {
        var config = BuildTranscriptionConfig(mode, customVocabulary, languageCodes);
        var request = new InteractionsRequest(
            model,
            [new InteractionsAudioInput("audio", audio.MimeType, audio.Data)],
            config is null ? null : new InteractionsGenerationConfig(config),
            continuationToken);
        return JsonSerializer.SerializeToUtf8Bytes(request, GeminiJsonContext.Default.InteractionsRequest);
    }

    /// <summary>
    /// The ONLY place a transcription config is built. Verbatim is the server
    /// default (omitting the field is byte-identical to sending it), so it is
    /// omitted unless something rides along. Vocabulary is orthogonal to the
    /// mode: it biases the recogniser either way. Languages are not: smart mode
    /// is silently switched off by them (<see cref="TranscriptionConfig"/>).
    /// </summary>
    internal static TranscriptionConfig? BuildTranscriptionConfig(
        TranscriptionMode mode, IReadOnlyList<string> customVocabulary, IReadOnlyList<string> languageCodes)
    {
        var vocabulary = customVocabulary.Count == 0 ? null : customVocabulary;
        var tags = languageCodes.Select(code => GeminiLocales.GetValueOrDefault(code)
            ?? (GeminiLocales.ContainsValue(code) ? code : null)).OfType<string>().ToArray();
        var languages = tags.Length == 0 ? null : tags;
        return mode switch
        {
            TranscriptionMode.Smart => new TranscriptionConfig("smart", vocabulary),
            _ => vocabulary is null && languages is null ? null : new TranscriptionConfig(null, vocabulary, languages),
        };
    }

    internal static bool SupportsLocale(string code) => GeminiLocales.ContainsKey(code) || GeminiLocales.ContainsValue(code);

    // Gemini transcribe language table, checked 2026-12-25.
    private static readonly Dictionary<string, string> GeminiLocales = new(StringComparer.Ordinal)
    {
        ["af"] = "af-ZA", ["ar"] = "ar-EG", ["az"] = "az-AZ", ["be"] = "be-BY", ["bg"] = "bg-BG",
        ["bn"] = "bn-BD", ["bs"] = "bs-BA", ["ca"] = "ca-ES", ["cs"] = "cs-CZ", ["da"] = "da-DK",
        ["de"] = "de-DE", ["el"] = "el-GR", ["en"] = "en-US", ["es"] = "es-419", ["et"] = "et-EE",
        ["fa"] = "fa-IR", ["fi"] = "fi-FI", ["fr"] = "fr-FR", ["gl"] = "gl-ES", ["gu"] = "gu-IN",
        ["he"] = "he-IL", ["hi"] = "hi-IN", ["hr"] = "hr-HR", ["hu"] = "hu-HU", ["hy"] = "hy-AM",
        ["id"] = "id-ID", ["is"] = "is-IS", ["it"] = "it-IT", ["ja"] = "ja-JP", ["ka"] = "ka-GE",
        ["kk"] = "kk-KZ", ["kn"] = "kn-IN", ["ko"] = "ko-KR", ["lt"] = "lt-LT", ["lv"] = "lv-LV",
        ["mk"] = "mk-MK", ["ml"] = "ml-IN", ["mr"] = "mr-IN", ["ms"] = "ms-MY", ["mt"] = "mt-MT",
        ["ne"] = "ne-NP", ["nl"] = "nl-NL", ["no"] = "nb-NO", ["pa"] = "pa-IN", ["pl"] = "pl-PL",
        ["pt"] = "pt-BR", ["ro"] = "ro-RO", ["ru"] = "ru-RU", ["sk"] = "sk-SK", ["sl"] = "sl-SI",
        ["sr"] = "sr-RS", ["sv"] = "sv-SE", ["sw"] = "sw-KE", ["te"] = "te-IN", ["th"] = "th-TH",
        ["tl"] = "fil-PH", ["tr"] = "tr-TR", ["uk"] = "uk-UA", ["vi"] = "vi-VN", ["zh"] = "cmn-Hans-CN",
    };

    internal static byte[] BuildCleanupBody(string prompt, string model)
    {
        // Google's Gemini 3.6 migration guide, 2026-12-30, also deprecates
        // sampling parameters for 3.5 Flash-Lite. Keep the 2.x controls.
        var legacy = model.StartsWith("gemini-2", StringComparison.Ordinal);
        var thinking = legacy
            ? new ThinkingConfig(ThinkingBudget: 0)
            : new ThinkingConfig(ThinkingLevel: "low");
        var request = new GenerateContentRequest(
            [new GeminiContent("user", [new GeminiPart(prompt)])],
            new GeminiGenerationConfig(Temperature: legacy ? 0 : null, ThinkingConfig: thinking));
        return JsonSerializer.SerializeToUtf8Bytes(request, GeminiJsonContext.Default.GenerateContentRequest);
    }

    /// <summary>
    /// The shared transport for every Gemini call: auth, the deadline and the
    /// status mapping. A per-minute 429 that names a short retry delay is
    /// honoured once (F5).
    /// </summary>
    /// <param name="path">The API path under the endpoint.</param>
    /// <param name="body">The JSON body.</param>
    /// <param name="endpoint">The configured endpoint.</param>
    /// <param name="deadline">The budget for each attempt.</param>
    /// <param name="modelLabel">The model, for error details.</param>
    /// <param name="modelIsInPath">
    /// False when the model is named in the BODY (interactions): a 403 or 404
    /// there may be about the endpoint rather than the model, so the detail
    /// names both.
    /// </param>
    /// <param name="cancellationToken">Cancels the request.</param>
    private async Task<byte[]> PostAsync(
        string path, byte[] body, Uri endpoint, TimeSpan deadline, string modelLabel, bool modelIsInPath, CancellationToken cancellationToken)
    {
        var url = GeminiConfig.Combine(endpoint, path);
        var started = _time.GetTimestamp();
        for (var attempt = 0; ; attempt++)
        {
            var remaining = deadline - _time.GetElapsedTime(started);
            var reply = await HttpTransport.SendAsync(_http, () => JsonPost(url, body), remaining, _time, cancellationToken, _network)
                .ConfigureAwait(false);
            if (reply.Status == 200)
            {
                return reply.Body;
            }
            var error = GeminiResponses.RequestError(reply.Status, reply.Body, modelLabel, modelIsInPath);
            if (error.Kind == TranscriptionErrorKind.RateLimitedTransient
                && GeminiResponses.RetryDelaySeconds(reply.Body, reply.RetryAfter) is double seconds)
            {
                error = HttpTransport.Throttle(_time.GetUtcNow(), seconds);
                if (attempt == 0 && seconds >= 0 && seconds <= HttpTransport.MaxInlineRetryWait.TotalSeconds
                    && TimeSpan.FromSeconds(seconds) is var wait && _time.GetElapsedTime(started) + wait < deadline)
                {
                    TranscriptionLog.WaitingForRetryDelay(_logger, seconds);
                    await Task.Delay(wait, _time, cancellationToken).ConfigureAwait(false);
                    cancellationToken.ThrowIfCancellationRequested();
                    if (_time.GetElapsedTime(started) < deadline)
                    {
                        continue;
                    }
                }
            }
            TranscriptionLog.HttpFailed(_logger, modelLabel, reply.Status, error.Kind);
            throw error;
        }
    }

    private HttpRequestMessage JsonPost(Uri url, byte[] body)
    {
        var request = Request(HttpMethod.Post, url);
        request.Content = new ByteArrayContent(body);
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        return request;
    }

    private HttpRequestMessage Request(HttpMethod method, Uri url)
    {
        if (_apiKey()?.Trim() is not { Length: > 0 } key)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Auth);
        }
        var request = new HttpRequestMessage(method, url);
        request.Headers.TryAddWithoutValidation("x-goog-api-key", key);
        return request;
    }
}
