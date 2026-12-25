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

using System.Diagnostics;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.Session;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// Transcription with Gemini: native smart or verbatim transcription, then the
/// optional tone pass, then the Dictionary.
/// </summary>
/// <remarks>
/// The upload format comes through <see cref="IAudioEncoder"/>; the app passes
/// <see cref="FlacEncoder"/>, as the macOS app uploads FLAC.
/// </remarks>
public sealed class GeminiTranscriptionService : ITranscriptionService
{
    private readonly GeminiClient _client;
    private readonly GeminiCleanupPass _cleanup;
    private readonly ITranscriptionPolicySource _policy;
    private readonly IDictionarySource _dictionary;
    private readonly IAudioEncoder _encoder;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;

    /// <summary>
    /// The Dictionary vocabulary that PROVABLY broke a request, as a key. Keyed on
    /// the vocabulary itself rather than a flag: editing the Dictionary changes
    /// the key and the next dictation tries again, so one bad entry cannot
    /// silently disable the feature with nothing telling the user why.
    /// </summary>
    private string? _suppressedVocabulary;

    /// <summary>Creates the service.</summary>
    public GeminiTranscriptionService(
        GeminiClient client,
        GeminiCleanupPass cleanup,
        ITranscriptionPolicySource policy,
        IDictionarySource dictionary,
        IAudioEncoder encoder,
        TimeProvider? time = null,
        ILogger<GeminiTranscriptionService>? logger = null)
    {
        _client = client;
        _cleanup = cleanup;
        _policy = policy;
        _dictionary = dictionary;
        _encoder = encoder;
        _time = time ?? TimeProvider.System;
        _logger = logger ?? (ILogger)NullLogger.Instance;
    }

    /// <inheritdoc />
    public async Task<TranscriptionResult> TranscribeAsync(
        string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken)
    {
        var policy = _policy.Current;
        var config = policy.Gemini;

        var started = Stopwatch.GetTimestamp();
        var upload = await _encoder.EncodeAsync(pcmPath, cancellationToken).ConfigureAwait(false);
        var encodeMilliseconds = (long)Stopwatch.GetElapsedTime(started).TotalMilliseconds;
        TranscriptionLog.AudioEncoded(_logger, upload.Data.Length, upload.MimeType, encodeMilliseconds);

        var vocabulary = BuildVocabularyPlan(context.Terms);
        var deadline = TimeoutPolicy.OverallDeadline(duration);
        // The primary, its silent retry and the second chance all go through
        // SendAsync, so a rare branch can never end up on a different pipeline.
        var asked = policy;
        var heard = await TranscriptionRetry.WithSecondChanceAsync(
                duration,
                primary: ct => TranscriptionRetry.WithSilentRetryAsync(
                    c => SendAsync(upload, asked, vocabulary, deadline, c), config.TranscribeModel, _time, _logger, ct),
                resend: ct =>
                {
                    // Word for word when the languages are known: only that mode
                    // can be told them, and smart mode has already had its turn.
                    asked = policy.Languages.Codes.Count == 0 ? policy : policy with { Mode = TranscriptionMode.Verbatim };
                    return SendAsync(upload, asked, vocabulary, deadline, ct);
                },
                isPlausible: text => context.Accepts(text, policy.Languages),
                _logger,
                cancellationToken)
            .ConfigureAwait(false);

        var raw = heard.Text;
        var modelId = $"{config.TranscribeModel}/{GeminiConfig.WireName(asked.Mode)}";
        if (!policy.CleanupPass)
        {
            // The Dictionary is a HARD guarantee on every path. The gate is
            // deliberately not run here: with no second model there is no
            // independent reference, and Validate(x, x) passes trivially.
            return new TranscriptionResult(raw, ReplacementEngine.Apply(_dictionary.ReplacementRules(), raw), modelId, heard.IsPartial);
        }
        var cleaned = await _cleanup.CleanupOrFallbackAsync(raw, context, config, cancellationToken).ConfigureAwait(false);
        return new TranscriptionResult(raw, cleaned, $"{modelId}+{config.CleanupModel}", heard.IsPartial);
    }

    private readonly record struct VocabularyPlan(IReadOnlyList<string> Dictionary, IReadOnlyList<string> Combined);

    /// <summary>
    /// The ONE place a transcription request is sent. A 400 with vocabulary
    /// attached fails open: if screen hints rode along with Dictionary terms,
    /// retry with the Dictionary alone first so one strange window token never
    /// drops or suppresses the user's Dictionary; only suppress the Dictionary
    /// snapshot when it was in the failing request and the vocabulary-free retry
    /// succeeded.
    /// </summary>
    private async Task<EngineTranscript> SendAsync(
        AudioUpload upload, TranscriptionPolicy policy, VocabularyPlan vocabulary, TimeSpan deadline, CancellationToken cancellationToken)
    {
        try
        {
            return await TransportAsync(upload, policy, vocabulary.Combined, deadline, cancellationToken).ConfigureAwait(false);
        }
        catch (TranscriptionException e) when (e.Kind == TranscriptionErrorKind.BadRequest && vocabulary.Combined.Count > 0 && !AudioLimits.IsLimit(e))
        {
            if (vocabulary.Dictionary.Count > 0
                && !vocabulary.Combined.SequenceEqual(vocabulary.Dictionary, StringComparer.Ordinal))
            {
                TranscriptionLog.ScreenVocabularyRejected(_logger, policy.Gemini.TranscribeModel);
                try
                {
                    return await TransportAsync(upload, policy, vocabulary.Dictionary, deadline, cancellationToken).ConfigureAwait(false);
                }
                catch (TranscriptionException dictError) when (dictError.Kind == TranscriptionErrorKind.BadRequest)
                {
                    // Dictionary itself failed too — fall through to the vocabulary-free retry.
                }
            }
            TranscriptionLog.VocabularyRejected(_logger, policy.Gemini.TranscribeModel);
            var text = await TransportAsync(upload, policy, [], deadline, cancellationToken).ConfigureAwait(false);
            // Latch only once the vocabulary-free retry SUCCEEDS and only when
            // the Dictionary itself was in the failed request (never latch empty
            // vocabulary over a bad screen hint, or over a 400 auth problem).
            if (vocabulary.Dictionary.Count > 0)
            {
                Volatile.Write(ref _suppressedVocabulary, Key(vocabulary.Dictionary));
            }
            return text;
        }
    }

    private Task<EngineTranscript> TransportAsync(
        AudioUpload upload, TranscriptionPolicy policy, IReadOnlyList<string> vocabulary, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var config = policy.Gemini;
        return SpokenLanguages.SendingAsync(
            policy.Mode == TranscriptionMode.Verbatim ? policy.Languages.Codes : [],
            codes => _client.TranscribeInteractionAsync(
                upload, config.TranscribeModel, config.Endpoint, policy.Mode, vocabulary, codes, deadline, cancellationToken));
    }

    /// <summary>
    /// The vocabulary for this dictation, unless the Dictionary's own vocabulary
    /// is the one that broke a request. Keyed on the Dictionary alone: screen
    /// hints change every dictation, so a key that included them would never match.
    /// Empty vocabulary is never suppressed.
    /// </summary>
    private VocabularyPlan BuildVocabularyPlan(IReadOnlyList<string> screenTerms)
    {
        var own = _dictionary.SanitizedVocabulary([]);
        var suppressed = Volatile.Read(ref _suppressedVocabulary);
        if (own.Count > 0 && suppressed is not null && string.Equals(suppressed, Key(own), StringComparison.Ordinal))
        {
            return new VocabularyPlan([], []);
        }
        return new VocabularyPlan(own, _dictionary.SanitizedVocabulary(screenTerms));
    }

    private static string Key(IReadOnlyList<string> vocabulary) => string.Join('\n', vocabulary);
}
