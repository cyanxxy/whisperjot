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

using System.Collections.Concurrent;
using System.Text.Json;
using Microsoft.Extensions.Logging;
using WhisperJot.Core.Network;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Text;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// OpenRouter's speech-to-text API: request fields, the model-name rule, error
/// mapping and response parsing, as pure functions. Shapes follow the macOS
/// engine (from the speech-to-text guide, the create-transcription reference
/// and the errors page as of 2026-11-12), pinned by shared/vectors/openrouter.json.
/// </summary>
public static class OpenRouterApi
{
    /// <summary>The API host.</summary>
    public static readonly Uri Host = new("https://openrouter.ai");

    /// <summary>
    /// The model used unless one is pinned in Settings → Advanced. It stays on
    /// 3.5 while the Gemini path ships <c>gemini-transcribe-1</c> because
    /// OpenRouter does not list Transcribe 1 (https://openrouter.ai/google as
    /// of 2026-12-16): move it when it does. Billed per token, which is what
    /// OpenRouter's in-flight budget holds against a small balance (see
    /// <see cref="HttpError"/>).
    /// </summary>
    public const string DefaultModel = "google/gemini-3.5-transcribe";

    /// <summary>
    /// The reference allows 1,000 keyterms of at most 100 characters; the count
    /// is capped as every other engine's is, since the vendors behind some
    /// models bill or slow down per term.
    /// </summary>
    public const int MaxKeyterms = 100;

    /// <summary>
    /// Counted in UTF-16 units, the longest of the ways a server can count (a
    /// JSON Schema <c>maxLength</c> counts code points, a JavaScript validator
    /// UTF-16 units). Counting what the user sees let an emoji or accented term
    /// through that the server rejects, and that 400 names keyterms, so the
    /// model was then taken for one that refuses them all.
    /// </summary>
    private const int MaxKeytermLength = 100;

    private const string InFlightBudget = "openrouter_in_flight_budget";

    /// <summary>
    /// The models the picker offers: OpenRouter's listing of each model the
    /// app also reaches with the vendor's own key, not the thirty-odd in its
    /// catalog. Each was sent a recording in the engine's request, Dictionary
    /// terms attached, on 2026-12-04. ElevenLabs is absent because OpenRouter
    /// lists Scribe v2, not the v3 the app uses. A model typed in Advanced is
    /// still sent.
    /// </summary>
    private static readonly string[] OfferedModels =
    [
        "google/gemini-3.5-transcribe", "meta/muse-voice-transcribe-1.0", "microsoft/mai-transcribe-2.5",
        "openai/gpt-transcribe", "x-ai/grok-stt-2.0",
    ];

    /// <summary>The limit sources of a spent budget: a guardrail's, the workspace's or the key's own credit limit.</summary>
    private static readonly string[] BudgetSources = ["openrouter_guardrail_budget", "openrouter_workspace_budget", "openrouter_key_limit"];

    /// <summary>The keyterms sent: single-line, at most 100 UTF-16 units, up to <see cref="MaxKeyterms"/>.</summary>
    public static IReadOnlyList<string> Keyterms(IReadOnlyList<string> keywords) =>
        [.. keywords
            .Where(k => k.Length <= MaxKeytermLength && !k.Any(IsNewline))
            .Take(MaxKeyterms)];

    /// <summary>
    /// The multipart fields before the file. <c>json</c>, the format parsed
    /// here (the multipart form rejects <c>text</c>, <c>srt</c> and <c>vtt</c>).
    /// <c>language</c> is added from Settings when there is one
    /// (<see cref="SpokenLanguages.HintFields"/>). No routing
    /// preferences: OpenRouter merges the account's own privacy settings into
    /// every request, and forcing one here could leave a model with no provider.
    /// </summary>
    public static IReadOnlyList<(string Name, string Value)> FormFields(string model, IReadOnlyList<string> keywords) =>
        [("model", model), ("response_format", "json"), .. Keyterms(keywords).Select(k => ("keyterms[]", k))];

    /// <summary>
    /// Why a typed model cannot be pinned, or null if it can. OpenRouter names
    /// models <c>vendor/model</c> with an optional <c>:variant</c>, so this is
    /// Gemini's rule plus exactly one slash.
    /// </summary>
    public static string? ModelProblem(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length == 0)
        {
            return null;
        }
        var parts = trimmed.Split('/');
        return parts.Length == 2 && parts.All(IsNamePart)
            ? null
            : "OpenRouter models are named vendor/model, like openai/whisper-1";
    }

    /// <summary>The model to use: the trimmed override when it is usable, otherwise <see cref="DefaultModel"/>.</summary>
    public static string ResolveModel(string? @override)
    {
        var trimmed = @override?.Trim();
        return string.IsNullOrEmpty(trimmed) || ModelProblem(trimmed) is not null ? DefaultModel : trimmed;
    }

    /// <summary>
    /// A model that cannot use keyterms rejects the whole request with a 400:
    /// "The selected model does not support keyterms." (the live API,
    /// 2026-12-04). OpenRouter refuses it itself, before any vendor is asked,
    /// and the status is shared with every other bad request, so the signal is
    /// the message naming the parameter. A vendor's own 400 does not name it
    /// (OpenAI's Whisper answers "HTTP 400: Invalid request.") and may be about
    /// one term rather than all of them, so it is not remembered: the shared
    /// service's resend without the Dictionary covers it.
    /// </summary>
    public static bool RefusesKeyterms(TranscriptionException error) =>
        error.Kind == TranscriptionErrorKind.BadRequest
        && error.Detail?.Contains("keyterm", StringComparison.OrdinalIgnoreCase) == true;

    /// <summary>
    /// A 502 is "Provider returned error": the vendor failed, for a reason
    /// OpenRouter does not pass on. The same audio is sent once more without
    /// the terms, in case one of them was the reason. It is not an answer
    /// about the model, so the next dictation sends them again.
    /// </summary>
    public static bool MaySurfaceKeyterms(TranscriptionException error) =>
        error.Kind == TranscriptionErrorKind.Network && string.Equals(error.Detail, "http_502", StringComparison.Ordinal);

    /// <summary>
    /// A model OpenRouter does not have, or one that does not transcribe, is a
    /// 400 "Model &lt;slug&gt; does not exist" (the live API, 2026-12-04), not
    /// the 404 its model pages give for an unknown model. The slug is matched
    /// too: a vendor's 400 about something else that does not exist is still a
    /// bad request.
    /// </summary>
    public static bool NamesMissingModel(string? message, string model) =>
        message?.Contains($"Model {model} does not exist", StringComparison.OrdinalIgnoreCase) == true;

    /// <summary>
    /// WAV, the one format every vendor behind the catalog takes: "Supported
    /// audio formats vary by provider" (the speech-to-text guide), Meta documents
    /// WAV alone, DeepInfra (which may serve Whisper, Qwen3-ASR, Nemotron and
    /// Voxtral) only <c>mp3</c> and <c>wav</c>, and OpenRouter picks the provider
    /// per request. Google's models keep FLAC, which Google documents and which
    /// keeps ten minutes inside Gemini's 20 MB inline request. (All read 2026-11-23.)
    /// </summary>
    public static bool SendsWav(string model)
    {
        ArgumentNullException.ThrowIfNull(model);
        return !model.StartsWith("google/", StringComparison.Ordinal);
    }

    /// <summary>
    /// The 503 the errors page documents as "There is no available model
    /// provider that meets your routing requirements": the account's privacy
    /// settings exclude every provider of the model, which waiting cannot fix.
    /// Every other 503 is an overloaded or restarting service.
    /// </summary>
    public static bool ExcludedByRouting(string? message) =>
        message?.Contains("routing requirements", StringComparison.OrdinalIgnoreCase) == true;

    /// <summary>
    /// The replies worth waiting out once, inside the dictation, for as long as
    /// their <c>Retry-After</c> header says: a rate limit, and the in-flight
    /// budget, which a balance below OpenRouter's threshold fills for a few
    /// seconds after every dictation while its cost settles.
    /// </summary>
    public static bool WaitsForRetryAfter(int status, ReadOnlySpan<byte> body) =>
        status == 429 || (status == 402 && IsInFlightHold(Limit(body)));

    /// <summary>
    /// Non-200 reply → failure class. A 402 or a budget 403 is told apart by
    /// <c>error.metadata.limit_source</c> and <c>reason</c>, as the limits page
    /// says to branch (as of 2026-11-20).
    /// </summary>
    public static TranscriptionException HttpError(int status, ReadOnlySpan<byte> body, string model)
    {
        var message = Multipart.ErrorMessage(body);
        var limit = Limit(body);
        return status switch
        {
            401 => new TranscriptionException(TranscriptionErrorKind.Auth),
            // Settings can fix it and a resend cannot: not BadRequest, which uploads again without the
            // Dictionary and then fails the recording for good.
            400 when NamesMissingModel(message, model) => new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, message, model),
            400 or 413 or 415 or 422 => new TranscriptionException(TranscriptionErrorKind.BadRequest, message ?? $"http_{status}"),
            // One request's up-front estimate is larger than the whole in-flight budget: retrying never fits,
            // but a model billed per second (no token estimate) does, and so does more credit; the message
            // says so, and the failed row stays retryable by hand.
            402 when ExceedsWholeBudget(limit) => new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, message, model),
            // Recent dictations' costs still settling, with credit left: it clears in seconds. Not "out of
            // credit", which tells the user to top up and makes History wait for the next day.
            402 when IsInFlightHold(limit) => new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient),
            // Out of credits, or the key's limit: waiting a minute does not clear it.
            402 => new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily),
            // A spent budget: the account's quota, not this model's.
            403 when limit.Source is { } source && BudgetSources.Contains(source, StringComparer.Ordinal) =>
                new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily),
            // A guardrail or a moderation flag: the key is fine but the request is refused, and the message says
            // why. Not BadRequest, which the shared service answers with a keyword-less re-upload.
            403 or 404 => new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, message, model),
            429 => new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient),
            503 when ExcludedByRouting(message) => new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, message, model),
            408 or (>= 500 and <= 599) => new TranscriptionException(TranscriptionErrorKind.Network, $"http_{status}"),
            _ => new TranscriptionException(TranscriptionErrorKind.Network, message ?? $"http_{status}"),
        };
    }

    /// <summary>
    /// One request's estimate is larger than the whole in-flight budget. The limits page pairs it with
    /// <c>openrouter_credits</c>; it is checked on its own, ahead of the source, because no wait ever fits it.
    /// </summary>
    private static bool ExceedsWholeBudget((string? Source, string? Reason) limit) => limit.Reason == "weight_exceeds_budget";

    /// <summary>The in-flight budget, full for now: it clears in seconds.</summary>
    private static bool IsInFlightHold((string? Source, string? Reason) limit) =>
        limit.Source == InFlightBudget && !ExceedsWholeBudget(limit);

    /// <summary><c>error.metadata.limit_source</c> and <c>reason</c>, each null when absent.</summary>
    private static (string? Source, string? Reason) Limit(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root
            || !root.TryGetProperty("error", out var error)
            || error.ValueKind != JsonValueKind.Object
            || !error.TryGetProperty("metadata", out var metadata)
            || metadata.ValueKind != JsonValueKind.Object)
        {
            return (null, null);
        }
        return (EngineJson.String(metadata, "limit_source"), EngineJson.String(metadata, "reason"));
    }

    /// <summary>The <c>text</c> of a transcription response.</summary>
    public static string ExtractText(ReadOnlySpan<byte> body) => EngineJson.RequiredString(body, "text");

    /// <summary>
    /// The transcription catalog, <c>{"data": [{"id", "name"}]}</c>, for the
    /// model picker: only the offered models are kept, so one OpenRouter has
    /// dropped is not shown; the name falls back to the id. Sorted as the macOS engine sorts: the name folded
    /// to lower case, then the id, code point by code point.
    /// </summary>
    public static IReadOnlyList<OpenRouterModel> Catalog(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root
            || !root.TryGetProperty("data", out var data)
            || data.ValueKind != JsonValueKind.Array)
        {
            return [];
        }
        return [.. data.EnumerateArray()
            .Select(entry => (Id: EngineJson.String(entry, "id"), Name: EngineJson.String(entry, "name")))
            .Where(entry => entry.Id is not null && OfferedModels.Contains(entry.Id, StringComparer.Ordinal))
            .Select(entry => new OpenRouterModel(entry.Id!, entry.Name ?? entry.Id!))
            .OrderBy(SortKey, CodePointComparer.Instance)];
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Globalization", "CA1308:Normalize strings to uppercase",
        Justification = "Mirrors the macOS sort, which folds to lower case; upper case orders [ \\ ] ^ _ ` differently, and the order is pinned by a shared vector.")]
    private static int[] SortKey(OpenRouterModel model) =>
        [.. model.Name.ToLowerInvariant().EnumerateRunes().Select(r => r.Value), 0, .. model.Id.EnumerateRunes().Select(r => r.Value)];

    /// <summary>Lexicographic order over code points, as Swift's <c>lexicographicallyPrecedes</c>.</summary>
    private sealed class CodePointComparer : IComparer<int[]>
    {
        public static readonly CodePointComparer Instance = new();

        public int Compare(int[]? x, int[]? y) =>
            x is null || y is null ? Comparer<int[]?>.Default.Compare(x, y) : ((ReadOnlySpan<int>)x).SequenceCompareTo(y);
    }

    /// <summary>The offered models OpenRouter lists right now; empty when the catalog could not be read. Needs no key.</summary>
    public static async Task<IReadOnlyList<OpenRouterModel>> TranscriptionModelsAsync(
        HttpClient http, CancellationToken cancellationToken, TimeProvider? time = null)
    {
        var reply = await new EngineHttp(http, static () => new Dictionary<string, string>(StringComparer.Ordinal), time)
            .GetAsync(new Uri(Host, "api/v1/models?output_modalities=transcription"), cancellationToken)
            .ConfigureAwait(false);
        return reply is { Status: 200 } ok ? Catalog(ok.Body) : [];
    }

    private static bool IsNamePart(string part) =>
        part.Length > 0
        && part.EnumerateRunes().All(rune => TextElements.IsAlphanumeric(rune) || rune.Value is '-' or '.' or '_' or ':');

    /// <summary>Swift's <c>CharacterSet.newlines</c>: U+000A–U+000D, U+0085, U+2028 and U+2029.</summary>
    private static bool IsNewline(char c) => c is (>= (char)0x0A and <= (char)0x0D) or (char)0x85 or (char)0x2028 or (char)0x2029;
}

/// <summary>One entry of OpenRouter's transcription catalog.</summary>
/// <param name="Id">The slug that is pinned and sent, such as <c>openai/whisper-1</c>.</param>
/// <param name="Name">What the picker shows.</param>
public sealed record OpenRouterModel(string Id, string Name);

/// <summary>The audio for whichever model is chosen: WAV, or FLAC for Google's.</summary>
/// <param name="model">The model in use, read per upload.</param>
public sealed class OpenRouterEncoder(Func<string> model) : IAudioEncoder
{
    private readonly FlacEncoder _flac = new();
    private readonly WavEncoder _wav = new();

    /// <inheritdoc />
    public Task<AudioUpload> EncodeAsync(string pcmPath, CancellationToken cancellationToken) =>
        OpenRouterApi.SendsWav(model())
            ? _wav.EncodeAsync(pcmPath, cancellationToken)
            : _flac.EncodeAsync(pcmPath, cancellationToken);
}

/// <summary>OpenRouter's transcription models over <c>POST /api/v1/audio/transcriptions</c>.</summary>
public sealed class OpenRouterEngine : ITranscriptionEngine
{
    private readonly EngineHttp _http;
    private readonly Func<string?> _modelOverride;
    private readonly Func<SpokenLanguages> _languages;

    /// <summary>
    /// The models that refused keyterms this run. The resend without them is
    /// <see cref="EngineTranscriptionService"/>'s, as for every engine; this
    /// only spares the next dictation on such a model the rejected upload.
    /// </summary>
    private readonly ConcurrentDictionary<string, bool> _refusedKeyterms = new(StringComparer.Ordinal);

    /// <summary>Creates the engine.</summary>
    /// <param name="http">A shared client with an infinite timeout.</param>
    /// <param name="apiKey">Reads the key at request time.</param>
    /// <param name="modelOverride">The model pinned in Settings → Advanced, read per request; blank or malformed means the default.</param>
    /// <param name="time">The clock for deadlines.</param>
    /// <param name="logger">Where log lines go.</param>
    /// <param name="network">What the OS says about connectivity, for telling an outage from a host that does not resolve.</param>
    /// <param name="languages">The languages the user dictates in, read per request; null for none chosen.</param>
    public OpenRouterEngine(
        HttpClient http,
        Func<string?> apiKey,
        Func<string?>? modelOverride = null,
        TimeProvider? time = null,
        ILogger<OpenRouterEngine>? logger = null,
        INetworkReachability? network = null,
        Func<SpokenLanguages>? languages = null)
    {
        _modelOverride = modelOverride ?? (() => null);
        _languages = languages ?? (() => SpokenLanguages.Automatic);
        _http = new EngineHttp(http, EngineHttp.KeyHeader("Authorization", apiKey, "Bearer "), time, logger, network);
    }

    /// <inheritdoc />
    public string ModelId => OpenRouterApi.ResolveModel(_modelOverride());

    /// <summary>
    /// Sends what <see cref="OpenRouterEncoder"/> made for the model; ten
    /// minutes of WAV (19.2 MB) is inside the 25 MB multipart cap. A model that refuses
    /// keyterms is remembered and gets none from then on; the Dictionary still
    /// corrects spellings afterwards.
    /// </summary>
    public async Task<string> TranscribeAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var model = ModelId;
        AudioLimits.CheckUpload(upload.Data.Length, TranscriptionProvider.OpenRouter);
        var terms = _refusedKeyterms.ContainsKey(model) ? [] : OpenRouterApi.Keyterms(keywords);
        try
        {
            return await SendAsync(upload, model, terms, deadline, cancellationToken).ConfigureAwait(false);
        }
        catch (TranscriptionException e) when (terms.Count > 0 && OpenRouterApi.RefusesKeyterms(e))
        {
            _refusedKeyterms[model] = true;
            throw;
        }
        catch (TranscriptionException e) when (terms.Count > 0 && OpenRouterApi.MaySurfaceKeyterms(e))
        {
            return await SendAsync(upload, model, [], deadline, cancellationToken).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// The key resource answers 401 for a bad key. Only the key is checked: a
    /// model is picked from the catalog, and one typed in Advanced that
    /// OpenRouter lacks fails its dictation as unavailable, with the audio
    /// kept — Settings would otherwise refuse a good key over a model name.
    /// </summary>
    public async Task<KeyCheck> ValidateKeyAsync(CancellationToken cancellationToken)
    {
        var reply = await _http.GetAsync(new Uri(OpenRouterApi.Host, "api/v1/key"), cancellationToken).ConfigureAwait(false);
        return reply switch
        {
            null => new KeyCheck.Unreachable(),
            { Status: 200 } => new KeyCheck.Valid(),
            { Status: var status } when KeyCheck.SaysNothing(status) => new KeyCheck.Unreachable(),
            var (body, _) => new KeyCheck.Rejected(Multipart.ErrorMessage(body)),
        };
    }

    private async Task<string> SendAsync(
        AudioUpload upload, string model, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var body = await SpokenLanguages.SendingAsync(_languages().HintFields(TranscriptionProvider.OpenRouter), async hints =>
        {
            var form = new Multipart();
            foreach (var (name, value) in OpenRouterApi.FormFields(model, keywords).Concat(hints))
            {
                form.Field(name, value);
            }
            form.File("file", upload.FileName, upload.MimeType, upload.Data.Span);
            return await _http.PostAsync(
                    new Uri(OpenRouterApi.Host, "api/v1/audio/transcriptions"),
                    form,
                    deadline,
                    model,
                    (status, data) => OpenRouterApi.HttpError(status, data, model),
                    OpenRouterApi.WaitsForRetryAfter,
                    cancellationToken)
                .ConfigureAwait(false);
        }).ConfigureAwait(false);
        return OpenRouterApi.ExtractText(body);
    }
}
