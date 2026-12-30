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
        ArgumentNullException.ThrowIfNull(context);
        cancellationToken.ThrowIfCancellationRequested();
        var policy = context.Selection?.Policy ?? _policy.Current;
        var started = Stopwatch.GetTimestamp();
        AudioUpload[] parts = _encoder is FlacEncoder
            ? await FlacEncoder.EncodeInlineAsync(pcmPath, cancellationToken).ConfigureAwait(false)
            : [await _encoder.EncodeAsync(pcmPath, cancellationToken).ConfigureAwait(false)];
        if (_logger.IsEnabled(LogLevel.Information))
        {
            var encodeMilliseconds = (long)Stopwatch.GetElapsedTime(started).TotalMilliseconds;
            var bytes = parts.Sum(part => part.Data.Length);
            TranscriptionLog.AudioEncoded(_logger, bytes, parts[0].MimeType, encodeMilliseconds);
        }
        return await TranscribePartsAsync(parts, duration, context, policy, cancellationToken).ConfigureAwait(false);
    }

    internal async Task<TranscriptionResult> TranscribePartsAsync(
        AudioUpload[] parts, TimeSpan duration, DictationContext context, TranscriptionPolicy policy, CancellationToken cancellationToken)
    {
        if (parts.Length == 0)
        {
            throw new TranscriptionException(TranscriptionErrorKind.EmptyTranscript);
        }
        var client = _client.ForRequest(context.Selection);
        var config = policy.Gemini;
        var vocabulary = BuildVocabularyPlan(context.Terms);
        var partDuration = duration / parts.Length;
        var deadline = TimeoutPolicy.OverallDeadline(partDuration);
        var raw = string.Empty;
        var partial = false;
        string? mode = null;
        foreach (var upload in parts)
        {
            cancellationToken.ThrowIfCancellationRequested();
            // The verbatim second chance belongs to this part alone.
            var asked = policy;
            EngineTranscript heard;
            try
            {
                heard = await TranscriptionRetry.WithSecondChanceAsync(
                    partDuration,
                    primary: ct => TranscriptionRetry.WithSilentRetryAsync(
                        c => SendAsync(client, upload, policy, vocabulary, deadline, c), config.TranscribeModel, _time, _logger, ct),
                    resend: ct =>
                    {
                        if (policy.Languages.Codes.Any(GeminiClient.SupportsLocale))
                        {
                            asked = policy with { Mode = TranscriptionMode.Verbatim };
                        }
                        return SendAsync(client, upload, asked, vocabulary, deadline, ct);
                    },
                    isPlausible: text => context.Accepts(text, policy.Languages),
                    _logger,
                    cancellationToken).ConfigureAwait(false);
            }
            catch (TranscriptionException e) when (raw.Length > 0)
            {
                // Earlier words are validated. Keep the master for Retry.
                TranscriptionLog.InteractionNotUsable(_logger, config.TranscribeModel, e.Kind);
                partial = true;
                break;
            }
            var partMode = GeminiConfig.WireName(asked.Mode);
            mode = mode is null || mode == partMode ? partMode : "mixed";
            partial |= heard.IsPartial;
            // Each part is trimmed and nonempty. Match LiveProtocol.joinFinals.
            if (raw.Length > 0 && !".,!?;:)]}…%".Contains(heard.Text[0], StringComparison.Ordinal))
            {
                raw += " ";
            }
            raw += heard.Text;
        }

        cancellationToken.ThrowIfCancellationRequested();
        var modelId = $"{config.TranscribeModel}/{mode}";
        if (!policy.CleanupPass)
        {
            // The Dictionary is a HARD guarantee on every path. The gate is
            // deliberately not run here: with no second model there is no
            // independent reference, and Validate(x, x) passes trivially.
            return new TranscriptionResult(raw, ReplacementEngine.Apply(_dictionary.ReplacementRules(), raw), modelId, partial);
        }
        var (cleaned, applied) = await _cleanup.TryCleanupAsync(raw, context, config, cancellationToken).ConfigureAwait(false);
        cancellationToken.ThrowIfCancellationRequested();
        return new TranscriptionResult(raw, cleaned, applied ? $"{modelId}+{config.CleanupModel}" : modelId, partial);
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
        GeminiClient client, AudioUpload upload, TranscriptionPolicy policy, VocabularyPlan vocabulary, TimeSpan deadline, CancellationToken cancellationToken)
    {
        try
        {
            return await TransportAsync(client, upload, policy, vocabulary.Combined, deadline, cancellationToken).ConfigureAwait(false);
        }
        catch (TranscriptionException e) when (e.Kind == TranscriptionErrorKind.BadRequest && vocabulary.Combined.Count > 0 && !AudioLimits.IsLimit(e))
        {
            if (vocabulary.Dictionary.Count > 0
                && !vocabulary.Combined.SequenceEqual(vocabulary.Dictionary, StringComparer.Ordinal))
            {
                TranscriptionLog.ScreenVocabularyRejected(_logger, policy.Gemini.TranscribeModel);
                try
                {
                    return await TransportAsync(client, upload, policy, vocabulary.Dictionary, deadline, cancellationToken).ConfigureAwait(false);
                }
                catch (TranscriptionException dictError) when (dictError.Kind == TranscriptionErrorKind.BadRequest && !AudioLimits.IsLimit(dictError))
                {
                    // Dictionary itself failed too — fall through to the vocabulary-free retry.
                }
            }
            TranscriptionLog.VocabularyRejected(_logger, policy.Gemini.TranscribeModel);
            var text = await TransportAsync(client, upload, policy, [], deadline, cancellationToken).ConfigureAwait(false);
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

    private static Task<EngineTranscript> TransportAsync(
        GeminiClient client, AudioUpload upload, TranscriptionPolicy policy, IReadOnlyList<string> vocabulary, TimeSpan deadline, CancellationToken cancellationToken)
    {
        var config = policy.Gemini;
        return SpokenLanguages.SendingAsync(
            policy.Mode == TranscriptionMode.Verbatim ? policy.Languages.Codes.Where(GeminiClient.SupportsLocale).ToArray() : Array.Empty<string>(),
            codes => client.TranscribeInteractionAsync(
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
        var own = _dictionary.GeminiVocabulary([]);
        var suppressed = Volatile.Read(ref _suppressedVocabulary);
        if (own.Count > 0 && suppressed is not null && string.Equals(suppressed, Key(own), StringComparison.Ordinal))
        {
            return new VocabularyPlan([], []);
        }
        return new VocabularyPlan(own, _dictionary.GeminiVocabulary(screenTerms));
    }

    private static string Key(IReadOnlyList<string> vocabulary) => string.Join('\n', vocabulary);
}
