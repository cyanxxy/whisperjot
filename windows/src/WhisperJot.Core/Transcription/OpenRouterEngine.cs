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
using System.Security.Cryptography;
using System.Text;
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
/// and the errors page as of 2026-12-30), pinned by shared/vectors/openrouter.json.
/// </summary>
public static class OpenRouterApi
{
    /// <summary>The API host.</summary>
    public static readonly Uri Host = new("https://openrouter.ai");

    /// <summary>
    /// The model used unless one is pinned in Settings → Advanced. It stays on
    /// 3.5 while the Gemini path ships <c>gemini-transcribe-1</c> because
    /// OpenRouter does not list Transcribe 1 (public STT catalog checked
    /// 2026-12-30): move it when it does. Billed per token, which is what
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
    /// Each picker model was tested with Dictionary terms on 2026-12-04.
    /// The public STT catalog also lists Scribe v3 (2026-12-30), but its
    /// uploads have not been verified. Advanced accepts other pins.
    /// </summary>
    private static readonly string[] OfferedModels =
    [
        "google/gemini-3.5-transcribe", "meta/muse-voice-transcribe-1.0", "microsoft/mai-transcribe-2.5",
        "openai/gpt-transcribe", "x-ai/grok-stt-2.0",
    ];

    /// <summary>The limit sources of a spent budget: a guardrail's, the workspace's or the key's own credit limit.</summary>
    private static readonly Dictionary<string, string> BudgetSources = new(StringComparer.Ordinal)
    {
        ["openrouter_guardrail_budget"] = "Ask your administrator to check the OpenRouter guardrail",
        ["openrouter_workspace_budget"] = "Check the OpenRouter workspace budget",
        ["openrouter_key_limit"] = "Check the spending limit on your OpenRouter key",
    };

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
    /// one term rather than all of them, so only a model-wide refusal is remembered.
    /// </summary>
    public static bool RefusesKeyterms(TranscriptionException error)
    {
        ArgumentNullException.ThrowIfNull(error);
        var first = error.Detail?.Split('.', 2)[0].Trim();
        return error.Kind == TranscriptionErrorKind.BadRequest && first is not null
            && (first.EndsWith("model does not support keyterms", StringComparison.OrdinalIgnoreCase)
                || first.EndsWith("model cannot use keyterms", StringComparison.OrdinalIgnoreCase));
    }

    /// <summary>A batch-only slug must stay visible until the user chooses a synchronous model.</summary>
    public static bool IsBatchOnly(string model) => model.Trim().EndsWith(":batch", StringComparison.OrdinalIgnoreCase);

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
    /// Shared wire rule for a rate limit or in-flight budget. Runtime policy
    /// also honors a 503 delay after excluding a routing refusal.
    /// </summary>
    public static bool WaitsForRetryAfter(int status, ReadOnlySpan<byte> body) =>
        status == 429 || (status == 402 && ReadError(body).IsInFlightHold);

    /// <summary>
    /// Non-200 reply → failure class. A 402 or a budget 403 is told apart by
    /// <c>error.metadata.limit_source</c> and <c>reason</c>, as the limits page
    /// says to branch (as of 2026-11-20).
    /// </summary>
    public static TranscriptionException HttpError(int status, ReadOnlySpan<byte> body, string model)
    {
        var fault = ReadError(body);
        var message = fault.Message;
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
            402 when fault.ExceedsWholeBudget => new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, message, model),
            // Recent dictations' costs still settling, with credit left: it clears in seconds. Not "out of
            // credit", which tells the user to top up and makes History wait for the next day.
            402 when fault.IsInFlightHold => new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient),
            // Out of credits, or the key's limit: waiting a minute does not clear it.
            402 => new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily),
            // A spent budget: the account's quota, not this model's.
            403 when fault.Source is { } source && BudgetSources.ContainsKey(source) =>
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

    // JsonElement.GetString can fail on malformed Unicode even after parsing
    // succeeds (.NET 10 System.Text.Json source, 2026-12-30).
    private static string? ErrorMessage(ReadOnlySpan<byte> body)
    {
        try
        {
            return Multipart.ErrorMessage(body);
        }
        catch (InvalidOperationException)
        {
            return null;
        }
    }

    private static string? ReadString(JsonElement element, string property)
    {
        try
        {
            return EngineJson.String(element, property);
        }
        catch (InvalidOperationException)
        {
            return null;
        }
    }

    private readonly record struct ErrorInfo(string? Message, string? Source, string? Reason, DateTimeOffset? Reset)
    {
        public bool ExceedsWholeBudget => Reason == "weight_exceeds_budget";
        public bool IsInFlightHold => Source == InFlightBudget && !ExceedsWholeBudget;
    }

    private static ErrorInfo ReadError(ReadOnlySpan<byte> body)
    {
        // A valid JSON prefix followed by garbage cannot establish a lasting refusal.
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root)
        {
            return default;
        }
        var message = ErrorMessage(body);
        return root.TryGetProperty("error", out var error) && error.ValueKind == JsonValueKind.Object
            && error.TryGetProperty("metadata", out var metadata) && metadata.ValueKind == JsonValueKind.Object
            ? new(message, ReadString(metadata, "limit_source"), ReadString(metadata, "reason"), BudgetReset(metadata))
            : new(message, null, null, null);
    }

    // Only an explicit UTC instant authorizes automatic replay. TryGetDateTimeOffset
    // alone accepts local times and excess fractional digits (Microsoft Learn, 2026-12-30).
    private static DateTimeOffset? BudgetReset(JsonElement metadata)
    {
        if (ReadString(metadata, "resets_at") is not { } raw)
        {
            return null;
        }
        var length = raw.EndsWith('Z') ? raw.Length - 1
            : raw.EndsWith("+00:00", StringComparison.Ordinal) ? raw.Length - 6 : 0;
        if ((length == 19 || (length is >= 21 and <= 29 && raw[19] == '.'))
            && metadata.GetProperty("resets_at").TryGetDateTimeOffset(out var reset))
        {
            return reset;
        }
        return null;
    }

    /// <summary>The <c>text</c> of a transcription response.</summary>
    public static string ExtractText(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root
            || (root.TryGetProperty("error", out var error) && error.ValueKind != JsonValueKind.Null))
        {
            throw EngineJson.Unparseable();
        }
        return ReadString(root, "text") ?? throw EngineJson.Unparseable();
    }

    // OpenRouter error and limits guides, 2026-12-30. Keep the wire mapping
    // separate from the retry decision, which also needs headers and a clock.
    internal static TranscriptionException ResponseError(HttpReply reply, TranscriptionException error, DateTimeOffset now)
    {
        if (reply.Status == 429 && reply.RetryForbidden)
        {
            return new TranscriptionException(TranscriptionErrorKind.RetryManually);
        }
        if (error.Kind == TranscriptionErrorKind.RateLimitedDaily)
        {
            var limit = ReadError(reply.Body);
            var guidance = BudgetSources.GetValueOrDefault(limit.Source ?? "", "Add OpenRouter credits");
            return limit.Reset > now
                ? new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient, guidance) { RetryNotBefore = limit.Reset }
                : new TranscriptionException(TranscriptionErrorKind.AccountAction, guidance);
        }
        if (error.Kind == TranscriptionErrorKind.RateLimitedTransient
            || (reply.Status == 503 && error.Kind == TranscriptionErrorKind.Network && reply.RetryAfter.HasValue))
        {
            return HttpTransport.Throttle(now, reply.RetryAfter, reply.Status == 429 ? reply.Reset : null);
        }
        // Raw messages can contain credentials, audio hints or transcript text.
        // Only the wire classifier and the choice of omitted fields see them.
        return error.Kind switch
        {
            TranscriptionErrorKind.Network => new(error.Kind, $"http_{reply.Status}"),
            TranscriptionErrorKind.BadRequest when reply.Status is 413 or 415 => AudioLimits.UnsupportedMedia(),
            TranscriptionErrorKind.BadRequest => new(error.Kind, $"OpenRouter rejected this request (HTTP {reply.Status})."),
            TranscriptionErrorKind.ModelUnavailable => new(error.Kind, reply.Status switch
            {
                400 => $"Model {error.Model} does not exist",
                402 => "Choose a cheaper model or add OpenRouter credits.",
                503 => "No provider meets your OpenRouter routing requirements.",
                _ => null,
            }, error.Model),
            _ => error,
        };
    }

    // GET /api/v1/key, 2026-12-30. Provisioning was the previous name for management.
    internal static KeyCheck CheckRole(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root
            || (root.TryGetProperty("error", out var error) && error.ValueKind != JsonValueKind.Null)
            || !root.TryGetProperty("data", out var data) || data.ValueKind != JsonValueKind.Object)
        {
            return new KeyCheck.Unreachable();
        }
        data.TryGetProperty("is_management_key", out var current);
        data.TryGetProperty("is_provisioning_key", out var legacy);
        if (current.ValueKind == JsonValueKind.True || legacy.ValueKind == JsonValueKind.True)
        {
            return new KeyCheck.Rejected("Use a standard OpenRouter API key.");
        }
        return (current.ValueKind, legacy.ValueKind) switch
        {
            (JsonValueKind.False, JsonValueKind.False or JsonValueKind.Undefined)
                or (JsonValueKind.Undefined, JsonValueKind.False) => new KeyCheck.Valid(),
            _ => new KeyCheck.Unreachable(),
        };
    }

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
            || (root.TryGetProperty("error", out var error) && error.ValueKind != JsonValueKind.Null)
            || !root.TryGetProperty("data", out var data)
            || data.ValueKind != JsonValueKind.Array)
        {
            return [];
        }
        return [.. data.EnumerateArray()
            .Select(entry => (Id: ReadString(entry, "id"), Name: ReadString(entry, "name")))
            .Where(entry => entry.Id is not null && OfferedModels.Contains(entry.Id, StringComparer.Ordinal))
            .Select(entry => new OpenRouterModel(entry.Id!, entry.Name ?? entry.Id!))
            .DistinctBy(model => model.Id, StringComparer.Ordinal)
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

    private readonly long? _credentialVersion;
    private readonly ConcurrentDictionary<string, (long? Version, string? Fingerprint)> _refusedKeyterms = new(StringComparer.Ordinal);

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

    private OpenRouterEngine(OpenRouterEngine source, TranscriptionSelection? selection)
    {
        _http = source._http.ForRequest(selection);
        var model = selection?.ModelId ?? source.ModelId;
        _modelOverride = () => model;
        var languages = selection?.Policy.Languages ?? source._languages();
        _languages = () => languages;
        _refusedKeyterms = source._refusedKeyterms;
        _credentialVersion = selection?.CredentialVersion ?? source._credentialVersion;
    }

    /// <inheritdoc />
    public ITranscriptionEngine ForRequest(TranscriptionSelection? selection) => new OpenRouterEngine(this, selection);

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
        var request = BeginRequest(upload, keywords, deadline);
        var heard = await request.SendAsync(cancellationToken).ConfigureAwait(false);
        if (!string.IsNullOrWhiteSpace(heard.Text))
        {
            request.Accept();
        }
        return heard.Text;
    }

    internal Request BeginRequest(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline) =>
        new(this, upload, keywords, deadline);

    /// <summary>
    /// The key resource answers 401 for a bad key. Only the key is checked: a
    /// model is picked from the catalog, and one typed in Advanced that
    /// OpenRouter lacks fails its dictation as unavailable, with the audio
    /// kept — Settings would otherwise refuse a good key over a model name.
    /// </summary>
    public async Task<KeyCheck> ValidateKeyAsync(CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        EngineHttp probe;
        try
        {
            probe = _http.Authorized(out _);
        }
        catch (TranscriptionException e) when (e.Kind == TranscriptionErrorKind.Auth)
        {
            return new KeyCheck.Rejected("Enter an OpenRouter API key.");
        }
        var reply = await probe.GetAsync(new Uri(OpenRouterApi.Host, "api/v1/key"), cancellationToken).ConfigureAwait(false);
        return reply switch
        {
            null => new KeyCheck.Unreachable(),
            { Status: 200 } ok => OpenRouterApi.CheckRole(ok.Body),
            { Status: var status } when KeyCheck.SaysNothing(status) => new KeyCheck.Unreachable(),
            _ => new KeyCheck.Rejected("Check your OpenRouter API key."),
        };
    }

    // Each subset is tried once after ambiguous 400s. An explicit refusal
    // removes that field from every future attempt, including the second chance.
    [Flags]
    private enum Fields
    {
        None = 0,
        Terms = 1,
        Language = 2,
    }

    internal sealed class Request
    {
        private static readonly Uri Destination = new(OpenRouterApi.Host, "api/v1/audio/transcriptions");
        private readonly OpenRouterEngine _engine;
        private readonly string _model;
        private readonly AudioUpload _upload;
        private readonly IReadOnlyList<string> _terms;
        private readonly IReadOnlyList<(string Name, string Value)> _language;
        private readonly TimeSpan _deadline;
        private readonly long _started;
        private readonly List<Fields> _remaining = [];
        private Fields _current;
        private bool _refused;
        private bool _retried;
        private string? _fingerprint;
        private EngineHttp Http => _engine._http;
        private TimeSpan Remaining => _deadline - Http.Time.GetElapsedTime(_started);

        internal Request(OpenRouterEngine engine, AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline)
        {
            _engine = engine;
            _started = Http.Time.GetTimestamp();
            _deadline = deadline;
            _model = engine.ModelId;
            if (OpenRouterApi.IsBatchOnly(_model))
            {
                throw new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, "Choose a synchronous transcription model.", _model);
            }
            AudioLimits.CheckUpload(upload.Data.Length, TranscriptionProvider.OpenRouter);
            _upload = upload;
            _terms = OpenRouterApi.Keyterms(keywords);
            _language = engine._languages().HintFields(TranscriptionProvider.OpenRouter);
            if (_terms.Count > 0) { _current |= Fields.Terms; }
            if (_language.Count > 0) { _current |= Fields.Language; }
            if (_current == (Fields.Terms | Fields.Language)) { _remaining.AddRange([Fields.Terms, Fields.Language]); }
            if (_current != Fields.None) { _remaining.Add(Fields.None); }
        }

        internal void Accept()
        {
            if (_refused)
            {
                _engine._refusedKeyterms[_model] = (_engine._credentialVersion, _fingerprint);
            }
        }

        private void Drop(Fields field)
        {
            _current &= ~field;
            _remaining.RemoveAll(fields => (fields & field) != 0 || fields == _current);
        }

        private bool Advance(TranscriptionException wire)
        {
            if (_remaining.Count == 0) { return false; }
            if ((_current & Fields.Terms) != 0 && wire.Detail?.Contains("keyterm", StringComparison.OrdinalIgnoreCase) == true)
            {
                _refused = OpenRouterApi.RefusesKeyterms(wire);
                Drop(Fields.Terms);
            }
            else if ((_current & Fields.Language) != 0 && wire.Detail?.Contains("language", StringComparison.OrdinalIgnoreCase) == true)
            {
                Drop(Fields.Language);
            }
            else
            {
                _current = _remaining[0];
                _remaining.RemoveAt(0);
            }
            return true;
        }

        private Task<HttpReply> DispatchAsync(CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (Remaining <= TimeSpan.Zero) { throw new TranscriptionException(TranscriptionErrorKind.Timeout); }
            var http = Http;
            if (_engine._credentialVersion is null)
            {
                // Standalone callers have no settings generation. Compare the
                // actual dispatch credential without retaining it between sends
                // (Microsoft Learn, SHA256.HashData, 2026-12-30).
                http = Http.Authorized(out var headers);
                var digest = Convert.ToBase64String(SHA256.HashData(Encoding.UTF8.GetBytes(headers["Authorization"])));
                _fingerprint ??= digest;
                if (!string.Equals(_fingerprint, digest, StringComparison.Ordinal))
                {
                    throw new TranscriptionException(TranscriptionErrorKind.RetryManually);
                }
            }
            if (_engine._refusedKeyterms.TryGetValue(_model, out var refusal)
                && refusal == (_engine._credentialVersion, _fingerprint))
            {
                Drop(Fields.Terms);
            }
            var form = new Multipart();
            var fields = OpenRouterApi.FormFields(_model, (_current & Fields.Terms) != 0 ? _terms : []);
            foreach (var (name, value) in fields.Concat((_current & Fields.Language) != 0 ? _language : []))
            {
                form.Field(name, value);
            }
            form.File("file", _upload.FileName, _upload.MimeType, _upload.Data.Span);
            return http.SendAsync(Destination, form.Finished(), form.ContentType, Remaining, cancellationToken);
        }

        internal async Task<EngineTranscript> SendAsync(CancellationToken cancellationToken)
        {
            while (true)
            {
                try
                {
                    var reply = await DispatchAsync(cancellationToken).ConfigureAwait(false);
                    cancellationToken.ThrowIfCancellationRequested();
                    if (reply.Status == 200)
                    {
                        return new EngineTranscript(OpenRouterApi.ExtractText(reply.Body));
                    }
                    var now = Http.Time.GetUtcNow();
                    var wire = OpenRouterApi.HttpError(reply.Status, reply.Body, _model);
                    var error = OpenRouterApi.ResponseError(reply, wire, now);
                    TranscriptionLog.HttpFailed(Http.Logger, _model, reply.Status, error.Kind);
                    if (reply.Status == 400 && wire.Kind == TranscriptionErrorKind.BadRequest && Advance(wire))
                    {
                        continue;
                    }
                    if (!_retried && wire.Kind != TranscriptionErrorKind.RateLimitedDaily
                        && error.Kind == TranscriptionErrorKind.RateLimitedTransient
                        && (error.RetryNotBefore is not null || reply.RetryAfter == 0))
                    {
                        var wait = (error.RetryNotBefore ?? now) - now;
                        if (wait <= HttpTransport.MaxInlineRetryWait && wait < Remaining)
                        {
                            _retried = true;
                            TranscriptionLog.WaitingForRetryAfter(Http.Logger, _model, reply.Status, wait.TotalSeconds);
                            await Task.Delay(wait, Http.Time, cancellationToken).ConfigureAwait(false);
                            cancellationToken.ThrowIfCancellationRequested();
                            if (Remaining > TimeSpan.Zero) { continue; }
                        }
                    }
                    throw error;
                }
                catch (TranscriptionException e) when (!_retried
                    && e.Kind is TranscriptionErrorKind.Network or TranscriptionErrorKind.Timeout
                    && Remaining > TranscriptionRetry.SilentRetryDelay)
                {
                    if (OpenRouterApi.MaySurfaceKeyterms(e)) { Drop(Fields.Terms); }
                    _retried = true;
                    TranscriptionLog.RetryingAfter(Http.Logger, _model, e.Kind);
                    await Task.Delay(TranscriptionRetry.SilentRetryDelay, Http.Time, cancellationToken).ConfigureAwait(false);
                }
            }
        }
    }
}
