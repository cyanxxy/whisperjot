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
/// Any non-Gemini engine as a transcription service: the shared retries, the
/// Dictionary, and Gemini's tone pass when it is on and a Gemini key exists.
/// </summary>
public sealed class EngineTranscriptionService : ITranscriptionService
{
    private readonly ITranscriptionEngine _engine;
    private readonly IAudioEncoder _encoder;
    private readonly GeminiCleanupPass _cleanup;
    private readonly ITranscriptionPolicySource _policy;
    private readonly IDictionarySource _dictionary;
    private readonly Func<bool> _hasGeminiKey;
    private readonly TimeProvider _time;
    private readonly ILogger _logger;

    /// <summary>Creates the service.</summary>
    /// <param name="engine">The vendor engine.</param>
    /// <param name="encoder">The upload format this engine's API takes.</param>
    /// <param name="cleanup">The Gemini tone pass; it never transcribes here.</param>
    /// <param name="policy">Settings, read once per dictation.</param>
    /// <param name="dictionary">Vocabulary and rules.</param>
    /// <param name="hasGeminiKey">Whether a Gemini key exists for the tone pass.</param>
    /// <param name="time">The clock for the retry pause.</param>
    /// <param name="logger">Where log lines go.</param>
    public EngineTranscriptionService(
        ITranscriptionEngine engine,
        IAudioEncoder encoder,
        GeminiCleanupPass cleanup,
        ITranscriptionPolicySource policy,
        IDictionarySource dictionary,
        Func<bool> hasGeminiKey,
        TimeProvider? time = null,
        ILogger<EngineTranscriptionService>? logger = null)
    {
        _engine = engine;
        _encoder = encoder;
        _cleanup = cleanup;
        _policy = policy;
        _dictionary = dictionary;
        _hasGeminiKey = hasGeminiKey;
        _time = time ?? TimeProvider.System;
        _logger = logger ?? (ILogger)NullLogger.Instance;
    }

    /// <inheritdoc />
    public async Task<TranscriptionResult> TranscribeAsync(
        string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken)
    {
        var keywords = _dictionary.SanitizedVocabulary(context.Terms);
        var deadline = TimeoutPolicy.OverallDeadline(duration);
        var upload = await _encoder.EncodeAsync(pcmPath, cancellationToken).ConfigureAwait(false);

        var isPartial = false;
        async Task<string> Send(CancellationToken ct)
        {
            var heard = await SendAsync(upload, keywords, deadline, ct).ConfigureAwait(false);
            isPartial = heard.IsPartial;
            return heard.Text;
        }

        var raw = await TranscriptionRetry.WithSecondChanceAsync(
                duration,
                // An engine that answers the same twice is not retried: a run
                // that timed out would only queue the retry behind itself, and
                // the on-device runtime already reruns on the CPU after a GPU fault.
                primary: ct => _engine.AnswersTheSameTwice
                    ? Send(ct)
                    : TranscriptionRetry.WithSilentRetryAsync(Send, _engine.ModelId, _time, _logger, ct),
                resend: ct => _engine.AnswersTheSameTwice ? Task.FromResult("") : Send(ct),
                _logger,
                cancellationToken)
            .ConfigureAwait(false);

        var policy = _policy.Current;
        if (!policy.CleanupPass || !_hasGeminiKey())
        {
            // The Dictionary's hard guarantee holds on every path.
            return new TranscriptionResult(raw, ReplacementEngine.Apply(_dictionary.ReplacementRules(), raw), _engine.ModelId, isPartial);
        }
        var cleaned = await _cleanup.CleanupOrFallbackAsync(raw, context, policy.Gemini, cancellationToken).ConfigureAwait(false);
        return new TranscriptionResult(raw, cleaned, $"{_engine.ModelId}+{policy.Gemini.CleanupModel}", isPartial);
    }

    /// <summary>
    /// The one place an engine request is sent. A 400 with keywords attached is
    /// retried once without them: one odd Dictionary entry must never break a
    /// dictation. (Every engine maps a bad key to auth, so this cannot mask one.)
    /// </summary>
    private async Task<EngineTranscript> SendAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken)
    {
        try
        {
            return await _engine.TranscriptAsync(upload, keywords, deadline, cancellationToken).ConfigureAwait(false);
        }
        catch (TranscriptionException e) when (e.Kind == TranscriptionErrorKind.BadRequest && keywords.Count > 0 && !AudioLimits.IsLimit(e))
        {
            TranscriptionLog.VocabularyRejected(_logger, _engine.ModelId);
            return await _engine.TranscriptAsync(upload, [], deadline, cancellationToken).ConfigureAwait(false);
        }
    }
}
