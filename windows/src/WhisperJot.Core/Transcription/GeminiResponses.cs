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
/// A strict contract would lose the message on one of them, and the user would
/// see "http_400" instead of "API key not valid".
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
        ["verification", "verify", "billing", "free tier", "credits"];

    private static readonly string[] DailyQuotaWords = ["per day", "daily limit", "quota exceeded"];

    /// <summary>
    /// The documented error-code vocabulary of this API, from
    /// https://aistudio.google.com/docs/api-errors (read 2026-11-05).
    /// <para>
    /// These are <c>snake_case</c> STRINGS, not google.rpc SCREAMING_CASE statuses
    /// and not numeric HTTP codes — and on an Interaction resource <c>code</c> is a
    /// URI identifying the error type, so every value is matched both whole and by
    /// its last path component. The page also states that unlisted codes default to
    /// the HTTP status rendered in snake_case, which is why the status arms in
    /// <see cref="HttpError"/> still carry their own verdicts.
    /// </para>
    /// </summary>
    private static class DocumentedCode
    {
        /// <summary>
        /// "Don't retry" in the docs' own words: no re-send can succeed until the
        /// user changes the request or the account. <c>deadline_exceeded</c> is
        /// deliberately absent — for us that is a timeout, already retryable.
        /// </summary>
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

        /// <summary>
        /// A documented code arrives either bare or as a URI ending in one, so both
        /// the whole value and its last component are offered to the sets above.
        /// </summary>
        public static bool Matches(HashSet<string> set, string raw)
        {
            if (raw.Length == 0)
            {
                return false;
            }
            if (set.Contains(raw))
            {
                return true;
            }
            var parts = raw.Split(['/', '#', ':'], StringSplitOptions.RemoveEmptyEntries);
            return parts.Length > 0 && set.Contains(parts[^1]);
        }
    }

    /// <summary>The parts of a google.rpc error body the mapping classifies on.</summary>
    /// <param name="Message">The service's own sentence, when it sent one.</param>
    /// <param name="Status">The google.rpc status string, when present.</param>
    /// <param name="Reasons">google.rpc.ErrorInfo reasons from <c>details</c>.</param>
    /// <param name="Code">
    /// The documented snake_case code (or the URI carrying it) when the body has
    /// one. Empty for the numeric <c>code: 400</c> form, which matches no
    /// documented code and must never be mistaken for one.
    /// </param>
    internal sealed record ErrorInfo(string? Message, string? Status, IReadOnlyList<string> Reasons, string Code = "")
    {
        /// <summary>
        /// Whether the key, as a key, is unusable. The <c>API_KEY_</c> reason family
        /// covers invalid (bad and expired), service-blocked and the referrer/IP
        /// restrictions. Interactions sometimes sends only a message with no
        /// details; every observed key failure names the key in it.
        /// </summary>
        public bool IsKeyProblem
        {
            get
            {
                if (DocumentedCode.Matches(DocumentedCode.Auth, Code) || Reasons.Any(reason => reason.StartsWith("API_KEY_", StringComparison.Ordinal) || KeyReasons.Contains(reason)))
                {
                    return true;
                }
                var message = Message ?? string.Empty;
                return message.Contains("api key", StringComparison.OrdinalIgnoreCase)
                    || message.Contains("api_key", StringComparison.OrdinalIgnoreCase)
                    || message.Contains("unregistered callers", StringComparison.OrdinalIgnoreCase);
            }
        }
    }

    /// <summary>
    /// Non-200 status and body → the failure class. The status alone lies about
    /// key problems: a bad or expired key is 400 API_KEY_INVALID on this API
    /// (measured), and a blocked or suspended key is 403. Both must be
    /// <see cref="TranscriptionErrorKind.Auth"/>: the retry queue keeps rows
    /// behind an auth wall and resumes on a key change, but marks bad requests
    /// permanently failed, and the pill only points at the key for auth.
    /// </summary>
    public static TranscriptionException HttpError(int status, ReadOnlySpan<byte> body, string modelLabel, bool modelIsInPath)
    {
        var info = ReadErrorInfo(body);
        // A key problem outranks everything: it is the one failure whose copy must
        // point at the key, and it arrives on several statuses.
        if (status == 401 || info.IsKeyProblem)
        {
            return new TranscriptionException(TranscriptionErrorKind.Auth);
        }
        switch (status)
        {
            case 400 when DocumentedCode.Matches(DocumentedCode.AccountWall, info.Code)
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

    /// <summary>
    /// The documented split is <c>quota_exceeded</c> versus
    /// <c>rate_limit_exceeded</c>/<c>too_many_requests</c>, so the code decides
    /// whenever the body carries one. <c>quotaId</c> is NOT in the documented
    /// Interactions error schema (which is code + message only), so the regex
    /// survives only as a fallback for the generateContent surface, where it was
    /// measured. A daily quota also names itself in the message on this surface,
    /// and misreading that as transient is the costlier mistake.
    /// </summary>
    private static TranscriptionException Throttling(ErrorInfo info, ReadOnlySpan<byte> body)
    {
        if (DocumentedCode.Matches(DocumentedCode.Quota, info.Code))
        {
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily);
        }
        if (DocumentedCode.Matches(DocumentedCode.Throttle, info.Code))
        {
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient);
        }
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
        if (DocumentedCode.Matches(DocumentedCode.Blocked, code))
        {
            return new TranscriptionException(TranscriptionErrorKind.SafetyBlocked);
        }
        if (DocumentedCode.Matches(DocumentedCode.Auth, code))
        {
            return new TranscriptionException(TranscriptionErrorKind.Auth);
        }
        if (DocumentedCode.Matches(DocumentedCode.Quota, code))
        {
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily);
        }
        if (DocumentedCode.Matches(DocumentedCode.AccountWall, code))
        {
            // A hard quota, not a bad request: the retry queue keeps an account wall
            // queued and re-drains it when the user changes the key or the plan,
            // which is exactly the recovery "add credits" needs.
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily);
        }
        if (DocumentedCode.Matches(DocumentedCode.Throttle, code))
        {
            return new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient);
        }
        if (DocumentedCode.Matches(DocumentedCode.NotFound, code))
        {
            return new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, info.Message, modelLabel);
        }
        if (DocumentedCode.Matches(DocumentedCode.Permanent, code))
        {
            return new TranscriptionException(
                TranscriptionErrorKind.BadRequest, info.Message ?? $"interaction_failed_{code}");
        }
        return DocumentedCode.Matches(DocumentedCode.Retryable, code)
            ? new TranscriptionException(TranscriptionErrorKind.Network, $"http_{code}")
            : null;
    }

    /// <summary>The error envelope's fields, tolerating both envelopes.</summary>
    public static ErrorInfo ReadErrorInfo(ReadOnlySpan<byte> body)
    {
        using var document = TryParse(body);
        if (document is null || !TryGetErrorObject(document.RootElement, out var error))
        {
            return new ErrorInfo(null, null, []);
        }
        var reasons = new List<string>();
        if (error.TryGetProperty("details", out var details) && details.ValueKind == JsonValueKind.Array)
        {
            foreach (var detail in details.EnumerateArray())
            {
                if (detail.ValueKind == JsonValueKind.Object && GetString(detail, "reason") is { } reason)
                {
                    reasons.Add(reason);
                }
            }
        }
        return new ErrorInfo(GetString(error, "message"), GetString(error, "status"), reasons, StringCode(error));
    }

    /// <summary>
    /// The fault recorded on a FAILED interaction resource. The resource records
    /// faults in <c>errors</c> — a plural ARRAY of <c>{code, message}</c> where
    /// <c>code</c> is a URI identifying the error type (api-reference/interactions-api,
    /// read 2026-11-05). The singular <c>error</c> object belongs to the streaming
    /// ErrorEvent and to the non-200 HTTP envelopes.
    /// <para>
    /// Reading only the singular form meant the detail was ALWAYS empty on a real
    /// failed interaction, so the key check, the safety check and the permanent-code
    /// check could never fire: a dead key, blocked content and a malformed request
    /// all came out as retryable network errors that re-uploaded on every drain.
    /// Both shapes are read because reading both costs nothing and only one of them
    /// can be wrong.
    /// </para>
    /// </summary>
    private static ErrorInfo InteractionFault(JsonElement root)
    {
        JsonElement fault;
        if (root.TryGetProperty("errors", out var errors)
            && errors.ValueKind == JsonValueKind.Array
            && errors.GetArrayLength() > 0
            && errors[0].ValueKind == JsonValueKind.Object)
        {
            fault = errors[0];
        }
        else if (root.TryGetProperty("error", out var single) && single.ValueKind == JsonValueKind.Object)
        {
            fault = single;
        }
        else
        {
            return new ErrorInfo(null, null, []);
        }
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
        return new ErrorInfo(GetString(fault, "message"), GetString(fault, "status"), reasons, StringCode(fault));
    }

    /// <summary>
    /// The documented code, which is always a string. A numeric <c>code: 400</c>
    /// stringifies to "400", matches no documented code, and must not be mistaken
    /// for one — so it reads as absent.
    /// </summary>
    private static string StringCode(JsonElement error) => GetString(error, "code") ?? GetString(error, "status") ?? string.Empty;

    /// <summary>The human-readable message from either envelope, or null.</summary>
    public static string? ErrorMessage(ReadOnlySpan<byte> body)
    {
        using var document = TryParse(body);
        return document is not null && TryGetErrorObject(document.RootElement, out var error)
            ? GetString(error, "message")
            : null;
    }

    /// <summary>
    /// The generateContent envelope: <c>candidates[0].content.parts[].text</c>.
    /// Empty text is returned as "" rather than thrown: the service owns the
    /// empty-transcript re-send, and the coordinator classifies silence by audio
    /// energy. Throwing here would send a quiet dictation down the failure path.
    /// </summary>
    public static string ExtractText(ReadOnlySpan<byte> body)
    {
        using var document = TryParse(body);
        if (document is null || document.RootElement.ValueKind != JsonValueKind.Object)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Network, "unparseable_response");
        }
        var root = document.RootElement;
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
        if (GetString(first, "finishReason") == "SAFETY")
        {
            throw new TranscriptionException(TranscriptionErrorKind.SafetyBlocked);
        }
        var text = new StringBuilder();
        if (first.TryGetProperty("content", out var content)
            && content.ValueKind == JsonValueKind.Object
            && content.TryGetProperty("parts", out var parts)
            && parts.ValueKind == JsonValueKind.Array)
        {
            foreach (var part in parts.EnumerateArray())
            {
                if (part.ValueKind == JsonValueKind.Object && GetString(part, "text") is { } piece)
                {
                    text.Append(piece);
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
    /// cursor. Empty text is "" for the same reason as <see cref="ExtractText"/>.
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
        using var document = TryParse(body);
        if (document is null || document.RootElement.ValueKind != JsonValueKind.Object)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Network, "unparseable_response");
        }
        var root = document.RootElement;
        var status = GetString(root, "status") ?? "missing";
        var text = InteractionText(root);
        var token = GetString(root, "continuation_token") is { Length: > 0 } value ? value : null;

        switch (status)
        {
            case "completed":
                // A completed interaction with no steps key at all is a shape we do
                // not understand, not an empty transcript — keep it retryable.
                if (!root.TryGetProperty("steps", out var steps) || steps.ValueKind != JsonValueKind.Array)
                {
                    throw new TranscriptionException(TranscriptionErrorKind.Network, "no_steps");
                }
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
            return string.Empty;
        }
        var text = new StringBuilder();
        foreach (var step in steps.EnumerateArray())
        {
            if (step.ValueKind != JsonValueKind.Object
                || GetString(step, "type") != "model_output"
                || !step.TryGetProperty("content", out var items)
                || items.ValueKind != JsonValueKind.Array)
            {
                continue;
            }
            foreach (var item in items.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Object && GetString(item, "type") == "text" && GetString(item, "text") is { } piece)
                {
                    text.Append(piece);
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
        var info = root.ValueKind == JsonValueKind.Object ? InteractionFault(root) : new ErrorInfo(null, null, []);
        var detail = info.Message ?? string.Empty;

        // The documented code is the authority; the message substrings below only
        // cover bodies that arrive without one.
        if (DocumentedError(info, modelLabel) is { } documented)
        {
            return documented;
        }
        if (detail.Contains("safety", StringComparison.OrdinalIgnoreCase)
            || detail.Contains("blocked", StringComparison.OrdinalIgnoreCase))
        {
            return new TranscriptionException(TranscriptionErrorKind.SafetyBlocked);
        }
        if (info.IsKeyProblem)
        {
            return new TranscriptionException(TranscriptionErrorKind.Auth);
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

    private static JsonDocument? TryParse(ReadOnlySpan<byte> body)
    {
        try
        {
            var reader = new Utf8JsonReader(body);
            return JsonDocument.TryParseValue(ref reader, out var document) ? document : null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static bool TryGetErrorObject(JsonElement root, out JsonElement error)
    {
        var envelope = root.ValueKind switch
        {
            JsonValueKind.Object => root,
            JsonValueKind.Array when root.GetArrayLength() > 0 && root[0].ValueKind == JsonValueKind.Object => root[0],
            _ => default,
        };
        if (envelope.ValueKind == JsonValueKind.Object
            && envelope.TryGetProperty("error", out error)
            && error.ValueKind == JsonValueKind.Object)
        {
            return true;
        }
        error = default;
        return false;
    }

    private static string? GetString(JsonElement element, string name) =>
        element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    [GeneratedRegex("\"quotaId\"\\s*:\\s*\"[^\"]*PerDay[^\"]*\"", RegexOptions.CultureInvariant)]
    private static partial Regex DailyQuota();

    [GeneratedRegex("\"retryDelay\"\\s*:\\s*\"([0-9.]+)s\"", RegexOptions.CultureInvariant)]
    private static partial Regex RetryDelay();
}
