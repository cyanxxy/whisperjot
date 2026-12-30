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

using WhisperJot.Core.Formatting;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// The settings one dictation is produced under, read ONCE per dictation: a
/// toggle flipped mid-flight must not change the rules a transcript is being
/// produced under.
/// </summary>
/// <param name="Gemini">Endpoint and models.</param>
/// <param name="Mode">Native verbatim or smart transcription.</param>
/// <param name="CleanupPass">Whether the Gemini tone pass runs over the transcript.</param>
public sealed record TranscriptionPolicy(
    GeminiConfig Gemini,
    TranscriptionMode Mode,
    bool CleanupPass)
{
    /// <summary>The languages the user dictates in.</summary>
    public SpokenLanguages Languages { get; init; } = SpokenLanguages.Automatic;
}

/// <summary>Where the transcription services read their settings. Implemented by the settings store.</summary>
public interface ITranscriptionPolicySource
{
    /// <summary>A snapshot of the current settings.</summary>
    TranscriptionPolicy Current { get; }

    /// <summary>Records a validation-gate trip and returns how many happened in the last 24 hours, this one included.</summary>
    int RecordGateTrip(DateTimeOffset now);

    /// <summary>
    /// Turns the tone pass off after repeated gate trips (F11). The store
    /// persists it and tells the UI, so the user sees why.
    /// </summary>
    void DisableCleanupPass();
}

/// <summary>What the transcription services need from the Dictionary. Implemented by the Dictionary store.</summary>
public interface IDictionarySource
{
    /// <summary>
    /// Correct terms as they go over the wire, for both the request's vocabulary
    /// and the cleanup prompt: newlines stripped, each term capped, a total byte
    /// ceiling, the user's own terms first. <paramref name="extra"/> (screen hints)
    /// goes after them, without duplicates. Never misspellings: biasing a
    /// recogniser toward "cooper netties" is actively harmful.
    /// </summary>
    IReadOnlyList<string> SanitizedVocabulary(IReadOnlyList<string> extra);

    /// <summary>Correct terms within Gemini's larger transcription budget.</summary>
    IReadOnlyList<string> GeminiVocabulary(IReadOnlyList<string> extra) => SanitizedVocabulary(extra);

    /// <summary>Spelling hints for the prompt (the top ten with misspellings).</summary>
    IReadOnlyList<ReplacementRule> Spellings();

    /// <summary>Every rule for <see cref="ReplacementEngine"/>.</summary>
    IReadOnlyList<ReplacementRule> ReplacementRules();
}
