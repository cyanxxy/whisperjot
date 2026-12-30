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
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// Pure parsing of Gemini responses and errors, pinned by canned bodies in
/// shared/vectors/gemini-errors.json. Responses are read with
/// <see cref="JsonDocument"/> rather than typed contracts because the two
/// surfaces disagree on envelopes (measured 2026-08-20):
/// <list type="bullet">
/// <item>generateContent bad key: <c>{"error":{...}}</c>; interactions: <c>[{"error":{...}}]</c> (array-wrapped)</item>
/// <item>generateContent bad model: <c>{"code":404,"status":"NOT_FOUND"}</c>; interactions: <c>{"code":"not_found"}</c> (string code)</item>
/// </list>
/// Both shapes feed the same classifier before server details are redacted.
/// </summary>
internal static partial class GeminiResponses
{
    private static readonly HashSet<string> KeyReasons =
        new(["CONSUMER_SUSPENDED", "SERVICE_DISABLED", "ACCESS_TOKEN_TYPE_UNSUPPORTED"], StringComparer.Ordinal);

    // "decode"/"decoding" rather than "could not decode": the server says "could
    // not BE decoded", which the literal phrases missed, and a message about
    // decoding is a permanent audio problem however it is worded.
    private static readonly string[] PermanentWords =
        ["invalid", "unsupported", "decode", "decoding", "malformed", "too long", "exceeds", "too large"];

    private static readonly string[] AccountWords =
        ["verification", "verify", "billing", "free tier", "credits", "project has been denied access"];

    private static readonly string[] KeyRejections =
        ["api key not valid", "invalid api key", "api key invalid", "api key is invalid",
         "api key expired", "api key blocked", "api key is blocked", "unregistered callers"];

    private static readonly string[] DailyQuotaWords = ["per day", "daily limit", "quota exceeded"];

    /// <summary>
    /// The documented error-code vocabulary of this API, from
    /// https://aistudio.google.com/docs/api-errors (checked 2026-12-30).
    /// <para>
    /// The interaction code can be a URI whose last component names the fault.
    /// For unlisted codes, use the HTTP status as the fallback.
    /// </para>
    /// </summary>
    private static class DocumentedCode
    {
        /// <summary>
        /// "Don't retry" in the docs' own words: no re-send can succeed until the
        /// user changes the request or the account. <c>deadline_exceeded</c> is
        /// deliberately absent — for us that is a timeout, already retryable.
        /// </summary>
        public static readonly HashSet<string> Media = new(
            ["payload_too_large", "unsupported_media_type", "unimplemented"], StringComparer.OrdinalIgnoreCase);

        public static readonly HashSet<string> Permanent = new(
            [
                "invalid_request", "out_of_range",
                "parameter_unknown", "already_exists", "unimplemented",
                "payload_too_large", "unsupported_media_type",
                // The google.rpc spelling of the same verdict: the documented code
                // on this API is invalid_request, but generateContent answers with
                // google.rpc statuses and a body may carry either.
                "invalid_argument",
            ],
            StringComparer.OrdinalIgnoreCase);

        /// <summary>The key itself is unusable.</summary>
        public static readonly HashSet<string> Auth = new(["authentication"], StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// Account-level walls: the request is well-formed but the account cannot
        /// serve it until the user acts. <c>payment_required</c> is the docs' 402,
        /// "the request won't succeed until credits are added".
        /// </summary>
        public static readonly HashSet<string> AccountWall =
            new(["payment_required", "permission_denied", "failed_precondition"], StringComparer.OrdinalIgnoreCase);

        /// <summary>A hard quota, as opposed to a per-minute throttle.</summary>
        public static readonly HashSet<string> Quota = new(["quota_exceeded"], StringComparer.OrdinalIgnoreCase);

        public static readonly HashSet<string> Throttle =
            new(["rate_limit_exceeded", "too_many_requests"], StringComparer.OrdinalIgnoreCase);

        /// <summary>Model or resource is gone or renamed — "fix your key" is wrong advice.</summary>
        public static readonly HashSet<string> NotFound =
            new(["not_found", "model_not_found"], StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// Generation blocked. NB "blocklist" does not contain "blocked" and none of
        /// these contain "safety", so substring matching on the message — which is
        /// all this client used to do — missed every one of them and left blocked
        /// content retrying forever.
        /// </summary>
        public static readonly HashSet<string> Blocked = new(
            [
                "safety", "recitation", "language", "prohibited_content", "spii",
                "blocklist", "image_safety", "image_prohibited_content",
                "image_recitation", "image_other", "content_blocked",
            ],
            StringComparer.OrdinalIgnoreCase);

        /// <summary>Retry with backoff, per the docs.</summary>
        public static readonly HashSet<string> Retryable = new(
            ["aborted", "api_error", "service_unavailable", "deadline_exceeded", "cancelled"],
            StringComparer.OrdinalIgnoreCase);
    }

    private enum FaultPriority { Unknown, Transient, Permanent, Limited, Account, Credential }

    // Google AI Studio API errors and project troubleshooting, 2026-12-30.
    // The code may be a URI. A quota or model message can mention a valid key.
    private sealed record ErrorInfo(string? Message, IReadOnlyList<string> Reasons, string Code)
    {
        public static readonly ErrorInfo Empty = new(null, [], string.Empty);

        public string CodeName { get; } = Code.Split(['/', '#', ':'], StringSplitOptions.RemoveEmptyEntries)
            .LastOrDefault()?.ToUpperInvariant() ?? string.Empty;

        private bool RejectedCredential => DocumentedCode.Auth.Contains(CodeName)
            || Reasons.Any(reason => reason.StartsWith("API_KEY_", StringComparison.Ordinal) || KeyReasons.Contains(reason));

        public bool IsKeyProblem
        {
            get
            {
                if (RejectedCredential)
                {
                    return true;
                }
                if (CodeName is not ("" or "INVALID_ARGUMENT" or "INVALID_REQUEST" or "PERMISSION_DENIED"))
                {
                    return false;
                }
                var message = Message?.Replace('_', ' ') ?? string.Empty;
                return KeyRejections.Any(word => message.Contains(word, StringComparison.OrdinalIgnoreCase));
            }
        }

        public bool RequiresAccountAction =>
            CodeName is "PAYMENT_REQUIRED" or "FAILED_PRECONDITION" or "FREE_TIER_VERIFICATION_REQUIRED"
            || NeedsAccountAction(CodeName is "" or "PERMISSION_DENIED" ? Message ?? string.Empty : string.Empty, Reasons);

        public FaultPriority Priority => this switch
        {
            { RejectedCredential: true } => FaultPriority.Credential,
            { RequiresAccountAction: true } => FaultPriority.Account,
            _ when IsKeyProblem || DocumentedCode.Quota.Contains(CodeName) => FaultPriority.Limited,
            _ when DocumentedCode.Blocked.Contains(CodeName) || DocumentedCode.Permanent.Contains(CodeName)
                || DocumentedCode.NotFound.Contains(CodeName) => FaultPriority.Permanent,
            _ when DocumentedCode.Throttle.Contains(CodeName) || DocumentedCode.Retryable.Contains(CodeName)
                => FaultPriority.Transient,
            _ => FaultPriority.Unknown,
        };
    }

    /// <summary>
    /// Non-200 status and body → the failure class. The status alone lies about
    /// key problems: a bad or expired key is 400 API_KEY_INVALID on this API
    /// (measured), and a blocked or suspended key is 403. Both must be
    /// <see cref="TranscriptionErrorKind.Auth"/>: the retry queue keeps rows
    /// behind an auth wall and resumes on a key change, but marks bad requests
    /// permanently failed, and the pill only points at the key for auth.
    /// </summary>
    public static TranscriptionException HttpError(int status, ReadOnlySpan<byte> body, string modelLabel, bool modelIsInPath) =>
        HttpError(status, body, modelLabel, modelIsInPath, ReadErrorInfo(body));

    private static TranscriptionException HttpError(
        int status, ReadOnlySpan<byte> body, string modelLabel, bool modelIsInPath, ErrorInfo info)
    {
        if (status == 401 || info.IsKeyProblem)
        {
            return new TranscriptionException(TranscriptionErrorKind.Auth);
        }
        if (DocumentedCode.Quota.Contains(info.CodeName))
        {
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily);
        }
        if (DocumentedCode.Throttle.Contains(info.CodeName))
        {
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient);
        }
        switch (status)
        {
            case 400 when DocumentedCode.AccountWall.Contains(info.CodeName)
                || NeedsAccountAction(info.Message ?? string.Empty, info.Reasons):
                return new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily);
            case 400 or 501:
                // Permanent: a malformed request. Retrying is pointless.
                return new TranscriptionException(TranscriptionErrorKind.BadRequest, info.Message ?? $"http_{status}");
            case 402:
                // "Don't retry: the request won't succeed until credits are added"
                // (docs/api-errors, read 2026-11-05). This used to fall into the
                // retryable default arm, so an account out of credits re-uploaded
                // every dictation on every drain forever. Every sibling engine
                // already treated 402/413 as non-retryable; Gemini did not.
                return new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily);
            case 413 or 415 or 416 or 422:
                // Payload too large / unsupported media / unprocessable: the same
                // bytes will be refused every time, as in the other engines.
                return new TranscriptionException(TranscriptionErrorKind.BadRequest, info.Message ?? $"http_{status}");
            case 403 or 404 when info.Message is { } wall && NeedsAccountAction(wall, info.Reasons):
                // Account verification and billing come back here too, and for those
                // the model and endpoint are both fine: pointing the user at Advanced
                // sends them to change config that is already correct.
                return new TranscriptionException(
                    TranscriptionErrorKind.ModelUnavailable,
                    $"{wall} (this is an account problem, not a key or model one — verify the account or enable billing where the key was issued)",
                    modelLabel);
            case 403 or 404 when !modelIsInPath:
                // Interactions names the model in the BODY, so this is a bad model
                // name, an endpoint override that does not serve this surface, or
                // the surface being unavailable to the key. All permanent until the
                // user changes something in Advanced, so the detail points there.
                // (It used to be a network error, which kept the row spinning in
                // the retry queue forever.)
                var prefix = info.Message is null ? string.Empty : info.Message + " ";
                return new TranscriptionException(
                    TranscriptionErrorKind.ModelUnavailable,
                    $"{prefix}(HTTP {status} from the transcription endpoint — check the model and endpoint in Settings → Advanced)",
                    modelLabel);
            case 403 or 404:
                // The key authenticated but cannot use this model: gated, renamed or
                // unknown. "Fix your key" would misdirect; name the model instead.
                return new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, info.Message, modelLabel);
            case 429:
                // Only a real daily quota is terminal; a per-minute throttle (or an
                // unparseable body) clears on its own and stays retryable. The retry
                // queue branches on exactly this to choose between "keep the row
                // queued" and "mark it failed", so getting it wrong either re-sends
                // against a spent quota until reset or fails a row that a minute's
                // wait would have fixed.
                return Throttling(info, body);
            case >= 500 and <= 599:
                return new TranscriptionException(TranscriptionErrorKind.Network, $"http_{status}");
            default:
                // An unlisted status: the docs say such codes default to the HTTP
                // status rendered in snake_case, so the body's own code is the only
                // thing that can classify it.
                return DocumentedError(info, modelLabel)
                    ?? new TranscriptionException(TranscriptionErrorKind.Network, info.Message ?? $"http_{status}");
        }
    }

    internal static TranscriptionException RequestError(int status, ReadOnlySpan<byte> body, string model, bool modelIsInPath)
    {
        var info = ReadErrorInfo(body);
        var error = HttpError(status, body, model, modelIsInPath, info);
        return RequestError(error, status, info);
    }

    // Shared wire vectors classify upstream details. Only local guidance may
    // leave the client, including when a failed interaction arrived with HTTP 200.
    internal static InteractionResponse ParseInteractionForRequest(ReadOnlySpan<byte> body, string model)
    {
        try
        {
            return ParseInteraction(body, model);
        }
        catch (TranscriptionException error)
        {
            throw RequestError(error, 200, ReadErrorInfo(body));
        }
    }

    private static TranscriptionException RequestError(TranscriptionException error, int status, ErrorInfo info)
    {
        if (error.Kind == TranscriptionErrorKind.Auth)
        {
            return error;
        }
        if (status == 402 || info.RequiresAccountAction
            || (error.Kind == TranscriptionErrorKind.RateLimitedDaily && DocumentedCode.AccountWall.Contains(info.CodeName)))
        {
            return new TranscriptionException(TranscriptionErrorKind.AccountAction);
        }
        if (status is 413 or 415 or 501 || DocumentedCode.Media.Contains(info.CodeName))
        {
            return AudioLimits.UnsupportedMedia();
        }
        return error.Kind switch
        {
            TranscriptionErrorKind.BadRequest => new(error.Kind, "Gemini could not process this request."),
            TranscriptionErrorKind.ModelUnavailable => new(error.Kind, "Check the Gemini model and endpoint in Advanced.", error.Model),
            TranscriptionErrorKind.Network => new(error.Kind, status == 200 ? "interaction_response" : $"http_{status}"),
            _ => error,
        };
    }

    internal static bool IsModelList(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        return document?.RootElement is { ValueKind: JsonValueKind.Object } root
            && !root.TryGetProperty("error", out _)
            && root.TryGetProperty("models", out var models) && models.ValueKind == JsonValueKind.Array
            && models.GetArrayLength() > 0 && models.EnumerateArray().All(model =>
                GetString(model, "name") is { } name && name.StartsWith("models/", StringComparison.Ordinal)
                && !name.AsSpan("models/".Length).IsWhiteSpace());
    }

    private static TranscriptionException Throttling(ErrorInfo info, ReadOnlySpan<byte> body)
    {
        if (DailyQuota().IsMatch(Encoding.UTF8.GetString(body)))
        {
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily);
        }
        var message = info.Message ?? string.Empty;
        return DailyQuotaWords.Any(word => message.Contains(word, StringComparison.OrdinalIgnoreCase))
            ? new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily)
            : new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient);
    }

    /// <summary>
    /// A 403 the user fixes on their ACCOUNT, not in this app. The docs list
    /// <c>FREE_TIER_VERIFICATION_REQUIRED</c> and billing-gated 403s among the
    /// reasons a key that authenticates still cannot run inference — which is also
    /// why a 200 from models.list is not proof the key works.
    /// </summary>
    private static bool NeedsAccountAction(string message, IReadOnlyList<string> reasons) =>
        reasons.Any(reason =>
            reason.Contains("VERIFICATION", StringComparison.Ordinal)
            || reason.Contains("BILLING", StringComparison.Ordinal))
        || AccountWords.Any(word => message.Contains(word, StringComparison.OrdinalIgnoreCase));

    /// <summary>
    /// The error the documented code alone justifies, or null when the body carries
    /// no code we recognise and the HTTP status must decide.
    /// <para>
    /// Ordered so the account- and content-level verdicts win over the generic
    /// "permanent request problem" bucket: those are the ones whose copy tells the
    /// user what to actually do.
    /// </para>
    /// </summary>
    private static TranscriptionException? DocumentedError(ErrorInfo info, string modelLabel)
    {
        var code = info.Code;
        if (code.Length == 0)
        {
            return null;
        }
        if (DocumentedCode.Blocked.Contains(info.CodeName))
        {
            return new TranscriptionException(TranscriptionErrorKind.SafetyBlocked);
        }
        if (DocumentedCode.Auth.Contains(info.CodeName))
        {
            return new TranscriptionException(TranscriptionErrorKind.Auth);
        }
        if (DocumentedCode.Quota.Contains(info.CodeName))
        {
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily);
        }
        if (DocumentedCode.AccountWall.Contains(info.CodeName))
        {
            // A hard quota, not a bad request: the retry queue keeps an account wall
            // queued and re-drains it when the user changes the key or the plan,
            // which is exactly the recovery "add credits" needs.
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily);
        }
        if (DocumentedCode.Throttle.Contains(info.CodeName))
        {
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient);
        }
        if (DocumentedCode.NotFound.Contains(info.CodeName))
        {
            return new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, info.Message, modelLabel);
        }
        if (DocumentedCode.Permanent.Contains(info.CodeName))
        {
            return new TranscriptionException(
                TranscriptionErrorKind.BadRequest, info.Message ?? $"interaction_failed_{code}");
        }
        return DocumentedCode.Retryable.Contains(info.CodeName)
            ? new TranscriptionException(TranscriptionErrorKind.Network, $"http_{code}")
            : null;
    }

    private static ErrorInfo ReadErrorInfo(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        return document is null ? ErrorInfo.Empty : InteractionFault(Envelope(document.RootElement));
    }

    // Interactions API, 2026-12-30. An earlier diagnostic must not hide a
    // credential refusal or another fault that cannot recover on retry.
    private static ErrorInfo InteractionFault(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object)
        {
            return ErrorInfo.Empty;
        }
        ErrorInfo? strongest = null;
        void Consider(JsonElement fault)
        {
            if (fault.ValueKind == JsonValueKind.Object)
            {
                var info = ReadFault(fault);
                if (strongest is null || info.Priority > strongest.Priority)
                {
                    strongest = info;
                }
            }
        }
        if (root.TryGetProperty("errors", out var errors) && errors.ValueKind == JsonValueKind.Array)
        {
            foreach (var fault in errors.EnumerateArray())
            {
                Consider(fault);
            }
        }
        if (root.TryGetProperty("error", out var single))
        {
            Consider(single);
        }
        return strongest ?? ErrorInfo.Empty;
    }

    private static ErrorInfo ReadFault(JsonElement fault)
    {
        var reasons = new List<string>();
        if (fault.TryGetProperty("details", out var details) && details.ValueKind == JsonValueKind.Array)
        {
            foreach (var detail in details.EnumerateArray())
            {
                if (detail.ValueKind == JsonValueKind.Object && GetString(detail, "reason") is { } reason)
                {
                    reasons.Add(reason);
                }
            }
        }
        return new ErrorInfo(GetString(fault, "message"), reasons, StringCode(fault));
    }

    /// <summary>
    /// The documented code, which is always a string. A numeric <c>code: 400</c>
    /// stringifies to "400", matches no documented code, and must not be mistaken
    /// for one — so it reads as absent.
    /// </summary>
    private static string StringCode(JsonElement error) => GetString(error, "code") ?? GetString(error, "status") ?? string.Empty;

    /// <summary>The human-readable message from either envelope, or null.</summary>
    public static string? ErrorMessage(ReadOnlySpan<byte> body) => ReadErrorInfo(body).Message;

    /// <summary>
    /// The generateContent envelope: <c>candidates[0].content.parts[].text</c>.
    /// The shared wire vectors represent absent parts as empty text.
    /// Cleanup treats an empty result as unavailable before the meaning gate.
    /// </summary>
    public static string ExtractText(ReadOnlySpan<byte> body)
    {
        using var document = EngineJson.Parse(body);
        if (document is null || document.RootElement.ValueKind != JsonValueKind.Object)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Network, "unparseable_response");
        }
        var root = document.RootElement;
        if ((root.TryGetProperty("error", out var error) && error.ValueKind != JsonValueKind.Null)
            || (root.TryGetProperty("errors", out var errors) && errors.ValueKind != JsonValueKind.Null
                && (errors.ValueKind != JsonValueKind.Array || errors.GetArrayLength() > 0)))
        {
            throw EngineJson.Unparseable();
        }
        if (root.TryGetProperty("promptFeedback", out var feedback)
            && feedback.ValueKind == JsonValueKind.Object
            && feedback.TryGetProperty("blockReason", out _))
        {
            throw new TranscriptionException(TranscriptionErrorKind.SafetyBlocked);
        }
        if (!root.TryGetProperty("candidates", out var candidates)
            || candidates.ValueKind != JsonValueKind.Array
            || candidates.GetArrayLength() == 0
            || candidates[0].ValueKind != JsonValueKind.Object)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Network, "no_candidates");
        }
        var first = candidates[0];
        var finish = GetString(first, "finishReason");
        if (finish == "SAFETY")
        {
            throw new TranscriptionException(TranscriptionErrorKind.SafetyBlocked);
        }
        // generateContent candidate and Part reference, 2026-12-30.
        if (finish != "STOP")
        {
            throw EngineJson.Unparseable();
        }
        var text = new StringBuilder();
        if (first.TryGetProperty("content", out var content)
            && content.ValueKind == JsonValueKind.Object
            && content.TryGetProperty("parts", out var parts)
            && parts.ValueKind == JsonValueKind.Array)
        {
            foreach (var part in parts.EnumerateArray())
            {
                if (part.ValueKind != JsonValueKind.Object)
                {
                    throw EngineJson.Unparseable();
                }
                if (part.TryGetProperty("thought", out var thought)
                    && thought.ValueKind is not (JsonValueKind.True or JsonValueKind.False))
                {
                    throw EngineJson.Unparseable();
                }
                var value = GetString(part, "text") ?? throw EngineJson.Unparseable();
                if (thought.ValueKind != JsonValueKind.True)
                {
                    text.Append(value);
                }
            }
        }
        return text.ToString();
    }

    /// <summary>
    /// One interaction response: the text it carried, and whether the server is
    /// waiting to be asked for the rest.
    /// </summary>
    /// <param name="Text">The transcript so far.</param>
    /// <param name="ContinuationToken">Non-null when another request should carry this token.</param>
    /// <param name="CutShort">The server stopped before the end of the audio and offered no way to resume, so words may be missing.</param>
    public sealed record InteractionResponse(string Text, string? ContinuationToken, bool CutShort = false);

    /// <summary>
    /// Parses the interactions envelope,
    /// <c>{"status","steps":[{"type","content":[{"type","text"}]}]}</c>. Only
    /// <c>model_output</c> steps count, so tool calls or reasoning never reach the
    /// cursor. A valid empty transcript can represent silence.
    /// It keeps any transcript the response carries. The rule
    /// throughout: text the server actually produced is never discarded because of
    /// the status beside it. A partial transcript is worth more to the user than a
    /// retry of a request that will be cut off at the same place.
    /// <para>
    /// The documented status values are SEVEN (api-reference/interactions-api, read
    /// 2026-11-05) and this client used to recognise one: everything else —
    /// including two statuses that arrive WITH usable transcript text — was thrown
    /// away as an unknown-status failure.
    /// </para>
    /// </summary>
    public static InteractionResponse ParseInteraction(ReadOnlySpan<byte> body, string modelLabel = "")
    {
        using var document = EngineJson.Parse(body);
        if (document is null || document.RootElement.ValueKind != JsonValueKind.Object)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Network, "unparseable_response");
        }
        var root = document.RootElement;
        var status = GetString(root, "status") ?? "missing";
        var text = status is "completed" or "incomplete" or "requires_continuation" ? InteractionText(root) : string.Empty;
        var token = GetString(root, "continuation_token") is { Length: > 0 } value ? value : null;

        switch (status)
        {
            case "completed":
                // A completed interaction with no steps key at all is a shape we do
                // not understand, not an empty transcript — keep it retryable.
                return new InteractionResponse(text, null);

            case "incomplete":
                // "Completed, but contains incomplete results (e.g. hitting
                // max_tokens)" — the words are REAL. The docs' SSE variant sets the
                // continuation token on this status, so offer it on; with none, the
                // partial text is the whole answer and still beats a re-send into
                // the same ceiling.
                if (text.Length > 0 || token is not null)
                {
                    return new InteractionResponse(text, token, CutShort: token is null);
                }
                throw new TranscriptionException(TranscriptionErrorKind.Network, "interaction_incomplete_empty");

            case "requires_continuation":
                if (token is null)
                {
                    // Resumable with nothing to resume from: salvage what came back,
                    // and keep the row retryable only if nothing did.
                    if (text.Length > 0)
                    {
                        return new InteractionResponse(text, null, CutShort: true);
                    }
                    throw new TranscriptionException(
                        TranscriptionErrorKind.Network, "interaction_continuation_missing_token");
                }
                return new InteractionResponse(text, token);

            case "in_progress":
            case "requires_action":
                // Only reachable with background/stream requests, which this client
                // never sends — retryable rather than terminal.
                throw new TranscriptionException(TranscriptionErrorKind.Network, $"interaction_status_{status}");

            default:
                throw MapInteractionStatus(status, root, modelLabel);
        }
    }

    /// <summary>
    /// <c>steps[].content[].text</c> over <c>model_output</c> steps only, so tool
    /// calls and reasoning never reach the cursor.
    /// </summary>
    private static string InteractionText(JsonElement root)
    {
        if (!root.TryGetProperty("steps", out var steps) || steps.ValueKind != JsonValueKind.Array)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Network, "no_steps");
        }
        static TranscriptionException Invalid() => new(TranscriptionErrorKind.Network, "invalid_output");
        var text = new StringBuilder();
        foreach (var step in steps.EnumerateArray())
        {
            if ((GetString(step, "type") ?? throw Invalid()) != "model_output")
            {
                continue;
            }
            if (!step.TryGetProperty("content", out var items) || items.ValueKind != JsonValueKind.Array)
            {
                throw Invalid();
            }
            foreach (var item in items.EnumerateArray())
            {
                if ((GetString(item, "type") ?? throw Invalid()) == "text")
                {
                    text.Append(GetString(item, "text") ?? throw Invalid());
                }
            }
        }
        return text.ToString();
    }

    /// <summary>
    /// HTTP 200 with a non-"completed" status. Unknown statuses are retryable
    /// (<see cref="TranscriptionErrorKind.Network"/>) on purpose: under
    /// never-lose-words the safe direction on an unrecognised string is keeping
    /// the row queued, not marking it failed. A failure whose reason can never
    /// change on a re-send (the key, or the request itself) is classified as such:
    /// retrying those burned quota on every drain.
    /// </summary>
    public static TranscriptionException MapInteractionStatus(string status, JsonElement root, string modelLabel = "")
    {
        if (status is not ("failed" or "error" or "cancelled"))
        {
            return new TranscriptionException(TranscriptionErrorKind.Network, $"interaction_status_{status}");
        }
        var info = InteractionFault(root);
        var detail = info.Message ?? string.Empty;

        // The documented code is the authority; the message substrings below only
        // cover bodies that arrive without one.
        if (info.IsKeyProblem)
        {
            return new TranscriptionException(TranscriptionErrorKind.Auth);
        }
        if (DocumentedError(info, modelLabel) is { } documented)
        {
            return documented;
        }
        if (detail.Contains("safety", StringComparison.OrdinalIgnoreCase)
            || detail.Contains("blocked", StringComparison.OrdinalIgnoreCase))
        {
            return new TranscriptionException(TranscriptionErrorKind.SafetyBlocked);
        }
        if (PermanentWords.Any(word => detail.Contains(word, StringComparison.OrdinalIgnoreCase)))
        {
            return new TranscriptionException(
                TranscriptionErrorKind.BadRequest, detail.Length == 0 ? $"interaction_failed_{info.Code}" : detail);
        }
        // Unknown and undescribed: retryable on purpose. Under never-lose-words the
        // safe direction on a string we do not recognise is keeping the row queued
        // and recoverable, not marking it permanently failed.
        return new TranscriptionException(TranscriptionErrorKind.Network, "interaction_failed");
    }

    /// <summary>
    /// A short retry hint from a 429: the Retry-After header, or the
    /// google.rpc.RetryInfo <c>"retryDelay": "2s"</c> detail in the body.
    /// </summary>
    public static double? RetryDelaySeconds(ReadOnlySpan<byte> body, double? retryAfterHeader)
    {
        if (retryAfterHeader is double header)
        {
            return header;
        }
        var match = RetryDelay().Match(Encoding.UTF8.GetString(body));
        return match.Success
            && double.TryParse(match.Groups[1].ValueSpan, NumberStyles.Float, CultureInfo.InvariantCulture, out var seconds)
            ? seconds
            : null;
    }

    private static JsonElement Envelope(JsonElement root) =>
        root.ValueKind == JsonValueKind.Array && root.GetArrayLength() > 0 ? root[0] : root;

    private static string? GetString(JsonElement element, string name)
    {
        try
        {
            return EngineJson.String(element, name);
        }
        catch (InvalidOperationException)
        {
            // .NET 10 JsonReaderHelper.Unescaping, checked 2026-12-30. Invalid
            // Unicode can fail on GetString after JsonDocument.Parse succeeded.
            // Treat it like a missing string so required text fails the round.
            return null;
        }
    }

    [GeneratedRegex("\"quotaId\"\\s*:\\s*\"[^\"]*PerDay[^\"]*\"", RegexOptions.CultureInvariant)]
    private static partial Regex DailyQuota();

    [GeneratedRegex("\"retryDelay\"\\s*:\\s*\"([0-9.]+)s\"", RegexOptions.CultureInvariant)]
    private static partial Regex RetryDelay();
}
