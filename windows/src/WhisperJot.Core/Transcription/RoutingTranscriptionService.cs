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

using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;

namespace WhisperJot.Core.Transcription;

/// <summary>Sends each dictation to the service authorized for this request.</summary>
public sealed class RoutingTranscriptionService : ITranscriptionService
{
    private readonly ITranscriptionService _gemini;
    private readonly IReadOnlyDictionary<TranscriptionProvider, ITranscriptionService> _others;

    /// <summary>Only explicitly registered services may receive audio.</summary>
    public RoutingTranscriptionService(
        ITranscriptionService gemini,
        IReadOnlyDictionary<TranscriptionProvider, ITranscriptionService> others)
    {
        _gemini = gemini;
        _others = others;
    }

    /// <summary>The services this build can transcribe with: Gemini first, then the rest in their declared order.</summary>
    public IReadOnlyList<TranscriptionProvider> Providers =>
        [TranscriptionProvider.Gemini, .. Enum.GetValues<TranscriptionProvider>().Where(_others.ContainsKey)];

    /// <inheritdoc />
    public Task<TranscriptionResult> TranscribeAsync(
        string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(context);
        cancellationToken.ThrowIfCancellationRequested();
        if (context.Selection is { } choice && (choice.Provider != context.Provider || !choice.IsAuthorized()))
        {
            throw new TranscriptionException(TranscriptionErrorKind.RetryManually);
        }
        if (context.Provider == TranscriptionProvider.Gemini)
        {
            return _gemini.TranscribeAsync(pcmPath, duration, context, cancellationToken);
        }
        if (context.Provider is { } provider && _others.TryGetValue(provider, out var service))
        {
            return service.TranscribeAsync(pcmPath, duration, context, cancellationToken);
        }
        throw new TranscriptionException(
            TranscriptionErrorKind.ModelUnavailable,
            "The requested service isn't part of this build, so nothing was sent anywhere", context.Provider?.StableId());
    }
}
