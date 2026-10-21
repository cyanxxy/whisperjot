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

    private static readonly HashSet<string> PermanentCodes =
        new(["400", "invalid_argument", "failed_precondition", "unimplemented"], StringComparer.Ordinal);

    private static readonly string[] PermanentWords =
        ["invalid", "unsupported", "could not decode", "cannot decode", "malformed", "too long", "exceeds"];

    /// <summary>The parts of a google.rpc error body the mapping classifies on.</summary>
    internal sealed record ErrorInfo(string? Message, string? Status, IReadOnlyList<string> Reasons)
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
                if (Reasons.Any(reason => reason.StartsWith("API_KEY_", StringComparison.Ordinal) || KeyReasons.Contains(reason)))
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
        switch (status)
        {
            case 401:
            case 400 or 403 when info.IsKeyProblem:
                return new TranscriptionException(TranscriptionErrorKind.Auth);
            case 400:
                // Permanent: a malformed request. Retrying is pointless.
                return new TranscriptionException(TranscriptionErrorKind.BadRequest, info.Message ?? $"http_{status}");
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
                    $"{prefix}(HTTP {status} from the transcription endpoint — check the model and endpoint in Settings → Advanced, or turn on “Use the previous transcription endpoint”)",
                    modelLabel);
            case 403 or 404:
                // The key authenticated but cannot use this model: gated, renamed or
                // unknown. "Fix your key" would misdirect; name the model instead.
                return new TranscriptionException(TranscriptionErrorKind.ModelUnavailable, info.Message, modelLabel);
            case 429:
                // Only a real daily quota is terminal; a per-minute throttle (or an
                // unparseable body) clears on its own and stays retryable.
                return DailyQuota().IsMatch(Encoding.UTF8.GetString(body))
                    ? new TranscriptionException(TranscriptionErrorKind.RateLimitedDaily)
                    : new TranscriptionException(TranscriptionErrorKind.RateLimitedTransient);
            case >= 500 and <= 599:
                return new TranscriptionException(TranscriptionErrorKind.Network, $"http_{status}");
            default:
                return new TranscriptionException(TranscriptionErrorKind.Network, info.Message ?? $"http_{status}");
        }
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
        return new ErrorInfo(GetString(error, "message"), GetString(error, "status"), reasons);
    }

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
    /// The interactions envelope: <c>{"status","steps":[{"type","content":[{"type","text"}]}]}</c>.
    /// Only <c>model_output</c> steps count, so tool calls or reasoning never reach
    /// the cursor. Empty text is "" for the same reason as <see cref="ExtractText"/>.
    /// </summary>
    public static string ExtractInteractionText(ReadOnlySpan<byte> body)
    {
        using var document = TryParse(body);
        if (document is null || document.RootElement.ValueKind != JsonValueKind.Object)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Network, "unparseable_response");
        }
        var root = document.RootElement;
        var status = GetString(root, "status") ?? "missing";
        if (status != "completed")
        {
            throw MapInteractionStatus(status, root);
        }
        if (!root.TryGetProperty("steps", out var steps) || steps.ValueKind != JsonValueKind.Array)
        {
            throw new TranscriptionException(TranscriptionErrorKind.Network, "no_steps");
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
    public static TranscriptionException MapInteractionStatus(string status, JsonElement root)
    {
        if (status is not ("failed" or "error"))
        {
            return new TranscriptionException(TranscriptionErrorKind.Network, $"interaction_status_{status}");
        }
        var hasError = root.ValueKind == JsonValueKind.Object
            && root.TryGetProperty("error", out var error)
            && error.ValueKind == JsonValueKind.Object;
        var detail = hasError ? GetString(root.GetProperty("error"), "message") ?? string.Empty : string.Empty;
        if (detail.Contains("safety", StringComparison.OrdinalIgnoreCase)
            || detail.Contains("blocked", StringComparison.OrdinalIgnoreCase))
        {
            return new TranscriptionException(TranscriptionErrorKind.SafetyBlocked);
        }
        if (new ErrorInfo(detail, null, []).IsKeyProblem)
        {
            return new TranscriptionException(TranscriptionErrorKind.Auth);
        }
        var code = hasError ? CodeText(root.GetProperty("error")) : string.Empty;
        if (PermanentCodes.Contains(code)
            || PermanentWords.Any(word => detail.Contains(word, StringComparison.OrdinalIgnoreCase)))
        {
            return new TranscriptionException(
                TranscriptionErrorKind.BadRequest, detail.Length == 0 ? $"interaction_failed_{code}" : detail);
        }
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

    /// <summary>The error code as text, whether it came as a number (generateContent) or a string (interactions).</summary>
    private static string CodeText(JsonElement error)
    {
        if (!error.TryGetProperty("code", out var code))
        {
            return string.Empty;
        }
#pragma warning disable CA1308 // Codes are compared against lowercase literals, as on macOS.
        return code.ValueKind switch
        {
            JsonValueKind.String => (code.GetString() ?? string.Empty).ToLowerInvariant(),
            JsonValueKind.Number => code.GetRawText().ToLowerInvariant(),
            _ => code.GetRawText().ToLowerInvariant(),
        };
#pragma warning restore CA1308
    }

    [GeneratedRegex("\"quotaId\"\\s*:\\s*\"[^\"]*PerDay[^\"]*\"", RegexOptions.CultureInvariant)]
    private static partial Regex DailyQuota();

    [GeneratedRegex("\"retryDelay\"\\s*:\\s*\"([0-9.]+)s\"", RegexOptions.CultureInvariant)]
    private static partial Regex RetryDelay();
}
