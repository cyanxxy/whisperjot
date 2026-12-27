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

using WhisperJot.Core.Session;

namespace WhisperJot.Core.Transcription.Gguf;

/// <summary>Asks of a finished recording: did anyone speak?</summary>
public interface ISpeechDetector
{
    /// <summary>
    /// Null is not "no": it means the detector cannot say, and the caller keeps
    /// whatever it would have done. Only false is a verdict, because a dropped
    /// dictation costs the user their words.
    /// </summary>
    Task<bool?> ContainsSpeechAsync(float[] samples, CancellationToken cancellationToken);
}

/// <summary>
/// Puts the speech detector in front of whichever service transcribes, the
/// cloud ones and the local ones alike: every model invents text for audio with
/// nobody in it. The macOS app's <c>SpeechGatedTranscriptionService</c>.
/// </summary>
public sealed class SpeechGatedTranscriptionService : ITranscriptionService
{
    private readonly ITranscriptionService _service;
    private readonly ISpeechDetector _detector;
    private readonly Func<bool> _enabled;

    /// <summary>Wraps a service.</summary>
    /// <param name="service">Asked when somebody spoke, or the detector cannot say.</param>
    /// <param name="detector">The detector.</param>
    /// <param name="enabled">The setting, read per dictation.</param>
    public SpeechGatedTranscriptionService(ITranscriptionService service, ISpeechDetector detector, Func<bool> enabled)
    {
        _service = service;
        _detector = detector;
        _enabled = enabled;
    }

    /// <inheritdoc />
    public async Task<TranscriptionResult> TranscribeAsync(
        string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken)
    {
        var verdict = _enabled() ? await DetectAsync(pcmPath, cancellationToken).ConfigureAwait(false) : null;
        if (verdict == false)
        {
            throw new TranscriptionException(TranscriptionErrorKind.NoSpeech);
        }
        try
        {
            return await _service.TranscribeAsync(pcmPath, duration, context, cancellationToken).ConfigureAwait(false);
        }
        catch (TranscriptionException error) when (verdict == true && error.Kind == TranscriptionErrorKind.EmptyTranscript)
        {
            throw new TranscriptionException(error.Kind, innerException: error) { HasSpeechEvidence = true };
        }
    }

    private async Task<bool?> DetectAsync(string pcmPath, CancellationToken cancellationToken)
    {
        byte[] pcm;
        try
        {
            pcm = await File.ReadAllBytesAsync(pcmPath, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return null; // the service reads the same file, and reports it properly
        }
        var samples = LocalModelEngine.Unpadded(pcm);
        return samples.Length == 0 ? null
            : await _detector.ContainsSpeechAsync(samples, cancellationToken).ConfigureAwait(false);
    }
}
