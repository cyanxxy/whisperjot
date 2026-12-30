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

namespace WhisperJot.Core.Transcription;

/// <summary>A transcription service other than Gemini: audio in, words out.</summary>
public interface ITranscriptionEngine
{
    /// <summary>Recorded in History as the model that produced the text.</summary>
    string ModelId { get; }

    /// <summary>Pin any mutable choices before encoding. Fixed engines already represent one choice.</summary>
    ITranscriptionEngine ForRequest(TranscriptionSelection? selection) => this;

    /// <summary>
    /// Whether the same audio always gets the same answer, as an on-device
    /// model's does. Then nothing is re-sent, neither after an empty answer nor
    /// after a failure: asking again would only run the model a second time
    /// for the same result.
    /// </summary>
    bool AnswersTheSameTwice => false;

    /// <summary>
    /// Transcribes <paramref name="upload"/> word for word. Throws
    /// <see cref="TranscriptionException"/> for everything the failure matrix knows.
    /// </summary>
    /// <param name="upload">The encoded audio.</param>
    /// <param name="keywords">Vocabulary hints; the engine drops any its API would reject.</param>
    /// <param name="deadline">The overall budget.</param>
    /// <param name="cancellationToken">Cancels the request.</param>
    Task<string> TranscribeAsync(AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken);

    /// <summary>
    /// The same, saying whether the model reached the end of the audio. The
    /// service asks this one; an engine whose API always answers for the whole
    /// recording only writes <see cref="TranscribeAsync"/>.
    /// </summary>
    /// <param name="upload">The encoded audio.</param>
    /// <param name="keywords">Vocabulary hints; the engine drops any its API would reject.</param>
    /// <param name="deadline">The overall budget.</param>
    /// <param name="cancellationToken">Cancels the request.</param>
    async Task<EngineTranscript> TranscriptAsync(
        AudioUpload upload, IReadOnlyList<string> keywords, TimeSpan deadline, CancellationToken cancellationToken) =>
        new(await TranscribeAsync(upload, keywords, deadline, cancellationToken).ConfigureAwait(false));
}

/// <summary>What an engine heard.</summary>
/// <param name="Text">The words.</param>
/// <param name="IsPartial">Some of the audio was never decoded, so words may be missing.</param>
public sealed record EngineTranscript(string Text, bool IsPartial = false);
