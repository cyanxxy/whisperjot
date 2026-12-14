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

using System.Text;
using WhisperJot.Core.Text;

namespace WhisperJot.Core.Transcription;

/// <summary>How the Gemini transcription model formats its output.</summary>
public enum TranscriptionMode
{
    /// <summary>
    /// Exactly what was said, punctuated. Verified 2026-08-20 against the live
    /// API to be byte-identical to sending no transcription config at all, so
    /// the field is omitted for it.
    /// </summary>
    Verbatim,

    /// <summary>
    /// The model removes fillers, collapses self-corrections ("at 1pm, actually
    /// no, 2pm"), formats spoken lists and adds paragraph breaks.
    /// </summary>
    Smart,
}

/// <summary>Where and with which models Gemini is called.</summary>
/// <param name="Endpoint">The API host (an override receives the API key, so it is validated first).</param>
/// <param name="TranscribeModel">The transcription model.</param>
/// <param name="CleanupModel">The text model for the optional tone pass.</param>
public sealed record GeminiConfig(Uri Endpoint, string TranscribeModel, string CleanupModel)
{
    /// <summary>The public Gemini API host.</summary>
    public static readonly Uri DefaultEndpoint = new("https://generativelanguage.googleapis.com");

    /// <summary>
    /// PRODUCT DECISION, not a tunable default: the app ships on
    /// gemini-transcribe-1 (Stable, released 2026-12-10), Google's named
    /// successor to gemini-3.5-transcribe with the same request schema
    /// (aistudio.google.com/docs/models/gemini-transcribe-1, checked 2026-12-14).
    /// Do not add automatic substitution. A user can still pin another model in
    /// Settings → Advanced.
    /// </summary>
    public const string DefaultTranscribeModel = "gemini-transcribe-1";

    /// <summary>The default tone-pass model.</summary>
    public const string DefaultCleanupModel = "gemini-3.5-flash-lite";

    /// <summary>The shipping configuration.</summary>
    public static GeminiConfig Default { get; } = new(DefaultEndpoint, DefaultTranscribeModel, DefaultCleanupModel);

    /// <summary>
    /// Why a typed endpoint override cannot be committed, or null if it can
    /// (blank means "use the default"). Stricter than "parses as a URL" on
    /// purpose: the override receives the API key, so a half-typed host
    /// ("https://g") or a clear-text scheme must never become live config.
    /// </summary>
    public static string? EndpointOverrideProblem(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length == 0)
        {
            return null;
        }
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var url) || url.Scheme.Length == 0)
        {
            return "Not a URL — start it with https://";
        }
        if (!string.Equals(url.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return "Must start with https:// — your API key travels with every request";
        }
        // A real host has a dot (or is localhost); "https://g" is a keystroke, not a destination.
        var host = url.Host;
        if (host.Length == 0 || !(host.Contains('.', StringComparison.Ordinal) || host == "localhost"))
        {
            return "That URL has no usable host";
        }
        return null;
    }

    /// <summary>
    /// Why a typed model override cannot be committed, or null if it can. The
    /// name is spliced into a request path, so whitespace and URL syntax are
    /// never part of a real model id.
    /// </summary>
    public static string? ModelOverrideProblem(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length == 0)
        {
            return null;
        }
        foreach (var rune in trimmed.EnumerateRunes())
        {
            var allowed = TextElements.IsAlphanumeric(rune)
                || rune.Value is '-' or '.' or '_';
            if (!allowed)
            {
                return "Model names are letters, digits, dots and dashes — no spaces or slashes";
            }
        }
        return null;
    }

    /// <summary>The model to use: the trimmed override when it is usable, otherwise <paramref name="fallback"/>.</summary>
    public static string ResolveModel(string? @override, string fallback)
    {
        var trimmed = @override?.Trim();
        return string.IsNullOrEmpty(trimmed) || ModelOverrideProblem(trimmed) is not null ? fallback : trimmed;
    }

    /// <summary>The wire name of <paramref name="mode"/> ("verbatim", "smart"), as History records it.</summary>
    public static string WireName(TranscriptionMode mode) => mode == TranscriptionMode.Smart ? "smart" : "verbatim";

    internal static Uri Combine(Uri endpoint, string path)
    {
        var builder = new StringBuilder(endpoint.GetLeftPart(UriPartial.Path).TrimEnd('/'));
        builder.Append('/').Append(path);
        return new Uri(builder.ToString(), UriKind.Absolute);
    }
}
