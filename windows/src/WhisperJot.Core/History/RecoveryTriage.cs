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

namespace WhisperJot.Core.History;

/// <summary>What to do with a dictation whose process died mid-flight.</summary>
public enum RecoveryDisposition
{
    /// <summary>A transcript was already stored: surface it, upload nothing.</summary>
    SurfaceStoredTranscript,
    /// <summary>Nothing to work from — write a terminal status rather than queue it.</summary>
    FailNoAudio,
    /// <summary>The most recent interruption, with audio: transcribe it once.</summary>
    AutoTranscribe,
    /// <summary>An older interruption with audio: visible and retryable, but never uploaded unasked.</summary>
    ManualRetry,
}

/// <summary>
/// The pure core of <see cref="RecoveryScanner"/>, extracted so both platforms
/// are pinned to the same answers by shared/vectors/recovery.json.
/// <para>
/// The whole contract used to be prose-matched between Swift and C#, and it had
/// already drifted: the ordering rule below is first in the Swift and was
/// asserted only in the C# tests. These rules decide whether a user's words come
/// back, so they are the last place to leave a handshake agreement.
/// </para>
/// </summary>
public static class RecoveryTriage
{
    /// <summary>The code an older interruption is parked under.</summary>
    public const string RecoveredCode = "recovered";

    /// <summary>The terminal code for a session with neither transcript nor audio.</summary>
    public const string NoAudioCode = "no_audio_file";

    /// <summary>
    /// The order of these checks IS the rule.
    /// <para>
    /// The transcript check MUST come first. Under "never keep audio" the
    /// recording is already purged by the time recovery runs, so checking audio
    /// first turned a session whose words were safely stored into a dead-end
    /// <see cref="NoAudioCode"/> failure — the words were right there and the
    /// user was told the recording was gone.
    /// </para>
    /// </summary>
    public static RecoveryDisposition Decide(bool hasTranscript, bool hasAudio, bool isMostRecent)
    {
        if (hasTranscript)
        {
            return RecoveryDisposition.SurfaceStoredTranscript;
        }
        if (!hasAudio)
        {
            return RecoveryDisposition.FailNoAudio;
        }
        // Only the most recent is transcribed automatically: a crash with ten
        // queued dictations must not spend ten uploads of the user's quota behind
        // their back.
        return isMostRecent ? RecoveryDisposition.AutoTranscribe : RecoveryDisposition.ManualRetry;
    }

    /// <summary>
    /// The code and message an older interruption is left with.
    /// <para>
    /// <see cref="RecoveredCode"/> is always set, because a row that kept its
    /// previous code (<c>engine_died</c>, say) would be picked up by the next
    /// automatic drain and uploaded on its own. The previous code moves to the
    /// message so the reason it was interrupted is not lost — but only when
    /// nothing more specific is already there.
    /// </para>
    /// </summary>
    public static (string Code, string? Message) ManualRetryLabels(string? previousCode, string? existingMessage) =>
        previousCode is not null and not RecoveredCode && existingMessage is null
            ? (RecoveredCode, previousCode)
            : (RecoveredCode, existingMessage);
}
