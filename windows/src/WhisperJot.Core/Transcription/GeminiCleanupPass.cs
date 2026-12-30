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

using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.Session;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// The optional Gemini tone pass over a finished transcript, whichever service
/// produced it. It can only ever improve the text: any failure, timeout or gate
/// rejection inserts the raw transcript instead, and the Dictionary's rules
/// apply on every path.
/// </summary>
public sealed class GeminiCleanupPass
{
    /// <summary>The cleanup budget: the probe median is 0.3 s, and a hard cap keeps the raw fallback fast.</summary>
    public static readonly TimeSpan Deadline = TimeSpan.FromSeconds(1.5);

    /// <summary>Gate trips within 24 hours after which the tone pass is turned off (F11).</summary>
    private const int AutoDegradeTrips = 3;

    private readonly GeminiClient _client;
    private readonly IDictionarySource _dictionary;
    private readonly ITranscriptionPolicySource _policy;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;

    /// <summary>Creates the pass.</summary>
    public GeminiCleanupPass(
        GeminiClient client,
        IDictionarySource dictionary,
        ITranscriptionPolicySource policy,
        TimeProvider? time = null,
        ILogger<GeminiCleanupPass>? logger = null)
    {
        _client = client;
        _dictionary = dictionary;
        _policy = policy;
        _time = time ?? TimeProvider.System;
        _logger = logger ?? (ILogger)NullLogger.Instance;
    }

    /// <summary>The cleaned transcript, or <paramref name="raw"/> with the Dictionary applied when cleanup cannot be trusted.</summary>
    public async Task<string> CleanupOrFallbackAsync(string raw, DictationContext context, GeminiConfig config, CancellationToken cancellationToken) =>
        (await TryCleanupAsync(raw, context, config, cancellationToken).ConfigureAwait(false)).Text;

    internal async Task<(string Text, bool Applied)> TryCleanupAsync(
        string raw, DictationContext context, GeminiConfig config, CancellationToken cancellationToken)
    {
        var rules = _dictionary.ReplacementRules();
        var prompt = PromptV1.CleanupPrompt(
            raw,
            PromptV1.ToneCategoryFor(context.TargetProcessName),
            _dictionary.SanitizedVocabulary(context.Terms),
            _dictionary.Spellings());
        string response;
        try
        {
            response = await _client.ForRequest(context.Selection, cleanup: true).CleanupAsync(prompt, config.CleanupModel, config.Endpoint, Deadline, cancellationToken)
                .ConfigureAwait(false);
        }
        catch (TranscriptionException e)
        {
            // A deadline miss or network hiccup on cleanup never costs the dictation.
            TranscriptionLog.CleanupUnavailable(_logger, e.Kind);
            return (ReplacementEngine.Apply(rules, raw), false);
        }

        var cleaned = ValidationGate.StripArtifacts(response);
        if (string.IsNullOrWhiteSpace(cleaned))
        {
            // A response containing only wrappers is unavailable, not a gate trip.
            return (ReplacementEngine.Apply(rules, raw), false);
        }
        var verdict = ValidationGate.Validate(raw, cleaned);
        if (!verdict.Accepted)
        {
            var trips = _policy.RecordGateTrip(_time.GetUtcNow());
            TranscriptionLog.CleanupRejected(_logger, verdict.Reason ?? "unknown", trips);
            if (trips >= AutoDegradeTrips && _policy.Current.CleanupPass)
            {
                _policy.DisableCleanupPass();
                TranscriptionLog.CleanupAutoDegraded(_logger);
            }
            return (ReplacementEngine.Apply(rules, raw), false);
        }
        // The Dictionary's hard guarantee: explicit wrong → right rules always win.
        return (ReplacementEngine.Apply(rules, cleaned), true);
    }
}
