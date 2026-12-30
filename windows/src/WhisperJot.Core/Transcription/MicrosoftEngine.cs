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

namespace WhisperJot.Core.Transcription;

/// <summary>
/// Microsoft's MAI-Transcribe-2.5 on an Azure "Microsoft Foundry resource for
/// Speech": request definition, error mapping and response parsing, as pure
/// functions. From Learn as of 2026-10-21: "MAI-Transcribe in Azure Speech"
/// (enhancedMode, transcribeStyle, phraseList, locales; WAV, MP3 or FLAC),
/// "Transcriptions - Transcribe" and "List Supported Locales" at api-version
/// 2025-10-15 (Ocp-Apim-Subscription-Key, TranscribeResult, Error), the fast
/// transcription guide (profanityFilterMode defaults to Masked) and the LLM
/// speech regions table. Pinned by shared/vectors/microsoft.json.
/// <para>
/// 2.5 takes the request 2 did ("MAI-Transcribe in Azure Speech", read
/// 2026-12-04): <c>enhancedMode.model</c> is "MAI-Transcribe-2" or
/// "MAI-Transcribe-2.5", and both take the same parameters in the same
/// regions. It is a public preview (Microsoft's announcement of 2026-12-03).
/// </para>
/// </summary>
public static class MicrosoftApi
{
    /// <summary>The model used unless one is pinned in Settings → Advanced.</summary>
    public const string DefaultModel = "MAI-Transcribe-2.5";

    /// <summary>The REST API version both calls use.</summary>
    public const string ApiVersion = "2025-10-15";

    /// <summary>Where MAI-Transcribe is served for batch, per the Learn regions table as of 2026-12-27.</summary>
    public static IReadOnlyList<string> BatchRegions { get; } =
        ["centralindia", "centralus", "eastus", "northeurope", "southeastasia", "swedencentral", "westeurope", "westus", "westus2"];

    /// <summary>
    /// Why a typed resource name can't be used, or null. It becomes a host
    /// name that receives the key, so only what Azure allows in one is let
    /// through: ASCII letters, digits and hyphens, not at either end.
    /// </summary>
    public static string? ResourceNameProblem(string raw)
    {
        var name = raw.Trim();
        if (name.Length == 0)
        {
            return "Enter your Azure resource name";
        }
        var allowed = name.All(c => c is (>= 'a' and <= 'z') or (>= 'A' and <= 'Z') or (>= '0' and <= '9') or '-');
        return allowed && name[0] != '-' && name[^1] != '-'
            ? null
            : "Just the resource's name — letters, digits and hyphens, not a URL";
    }

    /// <summary>The synchronous transcription endpoint on the user's resource.</summary>
    public static Uri TranscribeUri(string resource) =>
        new($"https://{resource}.cognitiveservices.azure.com/speechtotext/transcriptions:transcribe?api-version={ApiVersion}");

    /// <summary>The supported-locales list: needs the key and the resource, costs nothing.</summary>
    public static Uri LocalesUri(string resource) =>
        new($"https://{resource}.cognitiveservices.azure.com/speechtotext/transcriptions/locales?api-version={ApiVersion}");

    /// <summary>
    /// The <c>definition</c> part. <paramref name="clean"/> drops fillers —
    /// Microsoft's equivalent of smart mode, so it follows the Smart
    /// transcription switch. Profanity is asked for unmasked: the service masks
    /// by default, and a dictation must be what was said. <c>locales</c> is
    /// omitted for automatic detection.
    /// </summary>
    public static string Definition(string model, IReadOnlyList<string> keywords, bool clean) =>
        JsonSerializer.Serialize(
            new MicrosoftDefinition(
                new MicrosoftEnhancedMode(true, model, new MicrosoftModelOptions(clean ? "clean" : "verbatim")),
                keywords.Count > 0 ? new MicrosoftPhraseList(keywords) : null,
                "None"),
            EngineJsonContext.Default.MicrosoftDefinition);

    /// <summary>Non-200 reply → failure class.</summary>
    public static TranscriptionException HttpError(int status, ReadOnlySpan<byte> body, string model)
    {
        var (inner, message) = ErrorInfo(body);
        return status switch
        {
            401 or 403 => new TranscriptionException(TranscriptionErrorKind.Auth),
            400 or 413 or 415 or 422 =>
                new TranscriptionException(TranscriptionErrorKind.BadRequest, message ?? inner ?? $"http_{status}"),
            // The resource exists but does not serve this: usually a region without MAI-Transcribe.
            404 => new TranscriptionException(
                TranscriptionErrorKind.ModelUnavailable,
                (message is null ? string.Empty : message + " ") + $"(MAI-Transcribe runs in {string.Join(", ", BatchRegions)})",
                model),
            429 => new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient),
            >= 500 and <= 599 => new TranscriptionException(TranscriptionErrorKind.Network, $"http_{status}"),
            _ => new TranscriptionException(TranscriptionErrorKind.Network, message ?? $"http_{status}"),
        };
    }

    /// <summary>The full text, <c>combinedPhrases[].text</c> joined. No phrases at all is silence.</summary>
    public static string ExtractText(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root
            || !root.TryGetProperty("combinedPhrases", out var combined)
            || combined.ValueKind != JsonValueKind.Array)
        {
            throw EngineJson.Unparseable();
        }
        var texts = new List<string>();
        foreach (var phrase in combined.EnumerateArray())
        {
            // Azure Transcribe 2025-10-15, checked 2026-12-26. Dropping a
            // malformed phrase would publish a fragment as a complete answer.
            texts.Add(EngineJson.String(phrase, "text") ?? throw EngineJson.Unparseable());
        }
        return string.Join(' ', texts);
    }

    /// <summary>
    /// Azure's Error object (<c>message</c> and <c>innerError.code</c>),
    /// with or without an <c>error</c> wrapper: the reference shows the fields,
    /// not the nesting.
    /// </summary>
    internal static (string? Inner, string? Message) ErrorInfo(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document?.RootElement is not { ValueKind: JsonValueKind.Object } root)
        {
            return (null, null);
        }
        var error = root.TryGetProperty("error", out var wrapped) && wrapped.ValueKind == JsonValueKind.Object ? wrapped : root;
        string? inner = null;
        foreach (var name in new[] { "innerError", "innererror" })
        {
            if (error.TryGetProperty(name, out var value))
            {
                inner = EngineJson.String(value, "code");
                break;
            }
        }
        return (inner, EngineJson.String(error, "message"));
    }
}

/// <summary>
/// MAI-Transcribe-2.5 for a recording, through the synchronous transcription
/// endpoint: <c>definition</c> (JSON) and <c>audio</c> as multipart.
/// </summary>
public sealed class MicrosoftEngine : ITranscriptionEngine
{
    private readonly EngineHttp _http;
    private readonly Func<string> _resource;
    private readonly Func<bool> _clean;
    private readonly Func<string?> _modelOverride;

    /// <summary>Creates the engine.</summary>
    /// <param name="http">A shared client with an infinite timeout.</param>
    /// <param name="apiKey">Reads the Speech resource key at request time.</param>
    /// <param name="resource">The Azure resource name from Settings, read per request.</param>
    /// <param name="clean">Whether Smart transcription is on, read per request.</param>
    /// <param name="modelOverride">The model pinned in Settings → Advanced, read per request; blank or malformed means the default.</param>
    /// <param name="time">The clock for deadlines.</param>
    /// <param name="logger">Where log lines go.</param>
    /// <param name="network">What the OS says about connectivity, for telling an outage from a host that does not resolve.</param>
    public MicrosoftEngine(
        HttpClient http,
        Func<string?> apiKey,
        Func<string> resource,
        Func<bool> clean,
        Func<string?>? modelOverride = null,
        TimeProvider? time = null,
        ILogger<MicrosoftEngine>? logger = null,
        INetworkReachability? network = null)
    {
        _http = new EngineHttp(http, EngineHttp.KeyHeader("Ocp-Apim-Subscription-Key", apiKey), time, logger, network);
        _resource = resource;
        _clean = clean;
        _modelOverride = modelOverride ?? (() => null);
    }

    private MicrosoftEngine(MicrosoftEngine source, TranscriptionSelection? selection)
    {
        _http = source._http.ForRequest(selection);
        var model = selection?.ModelId ?? source.ModelId;
        _modelOverride = () => model;
        var clean = selection is null ? source._clean() : selection.Policy.Mode == TranscriptionMode.Smart;
        _clean = () => clean;
        var resource = selection?.MicrosoftResource ?? source._resource();
        _resource = () => resource;
    }

    /// <inheritdoc />
    public ITranscriptionEngine ForRequest(TranscriptionSelection? selection) => new MicrosoftEngine(this, selection);

    /// <inheritdoc />
    public string ModelId => GeminiConfig.ResolveModel(_modelOverride(), MicrosoftApi.DefaultModel);

    /// <summary>Sends whatever the encoder produced; the composition root picks FLAC, which the guide lists.</summary>
    public async Task<string> TranscribeAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var model = ModelId;
        var name = _resource().Trim();
        if (MicrosoftApi.ResourceNameProblem(name) is { } problem)
        {
            // A missing resource is a setup problem, not a bad request: the
            // queue keeps the recording until Settings changes.
            throw new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, problem, model);
        }
        var form = new Multipart();
        form.Field("definition", MicrosoftApi.Definition(model, keywords, _clean()), "application/json");
        form.File("audio", upload.FileName, upload.MimeType, upload.Data.Span);
        var body = await _http.PostAsync(
                MicrosoftApi.TranscribeUri(name),
                form,
                deadline,
                model,
                (status, data) => MicrosoftApi.HttpError(status, data, model),
                cancellationToken)
            .ConfigureAwait(false);
        return MicrosoftApi.ExtractText(body);
    }

    /// <summary>
    /// Checks the locales list. It cannot tell whether the resource's region
    /// serves MAI — the first dictation does, as a model error naming the
    /// regions that do.
    /// </summary>
    public async Task<KeyCheck> ValidateKeyAsync(CancellationToken cancellationToken)
    {
        var name = _resource().Trim();
        if (MicrosoftApi.ResourceNameProblem(name) is { } problem)
        {
            return new KeyCheck.Rejected(problem);
        }
        var reply = await _http.GetAsync(MicrosoftApi.LocalesUri(name), cancellationToken).ConfigureAwait(false);
        return reply switch
        {
            null => new KeyCheck.Unreachable(),
            { Status: 200 } => new KeyCheck.Valid(),
            { Status: var status } when KeyCheck.SaysNothing(status) => new KeyCheck.Unreachable(),
            var (body, _) => new KeyCheck.Rejected(MicrosoftApi.ErrorInfo(body).Message),
        };
    }
}
