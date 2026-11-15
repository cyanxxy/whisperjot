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

/// <summary>Sends each dictation to the service the user picked, read at the moment it is sent.</summary>
public sealed class RoutingTranscriptionService : ITranscriptionService
{
    private readonly ITranscriptionService _gemini;
    private readonly IReadOnlyDictionary<TranscriptionProvider, ITranscriptionService> _others;
    private readonly Func<TranscriptionProvider> _provider;

    /// <summary>
    /// Creates the router. A cloud provider missing from <paramref name="others"/>
    /// falls back to Gemini rather than failing: the default is always there.
    /// An on-device one never does: the user chose it so the audio would stay
    /// on this PC, and Gemini would upload it.
    /// </summary>
    public RoutingTranscriptionService(
        ITranscriptionService gemini,
        IReadOnlyDictionary<TranscriptionProvider, ITranscriptionService> others,
        Func<TranscriptionProvider> provider)
    {
        _gemini = gemini;
        _others = others;
        _provider = provider;
    }

    /// <summary>The services this build can transcribe with: Gemini first, then the rest in their declared order.</summary>
    public IReadOnlyList<TranscriptionProvider> Providers =>
        [TranscriptionProvider.Gemini, .. Enum.GetValues<TranscriptionProvider>().Where(_others.ContainsKey)];

    /// <inheritdoc />
    public Task<TranscriptionResult> TranscribeAsync(
        string pcmPath, TimeSpan duration, DictationContext context, CancellationToken cancellationToken)
    {
        var provider = _provider();
        if (_others.TryGetValue(provider, out var service))
        {
            return service.TranscribeAsync(pcmPath, duration, context, cancellationToken);
        }
        if (provider.RunsOnThisPc())
        {
            // Kept in History as a model failure; choosing another service or
            // a build with the runtime drains it.
            throw new TranscriptionException(
                TranscriptionErrorKind.ModelUnavailable,
                $"{provider.DisplayName()} isn't part of this build, so nothing was sent anywhere", provider.StableId());
        }
        return _gemini.TranscribeAsync(pcmPath, duration, context, cancellationToken);
    }
}
