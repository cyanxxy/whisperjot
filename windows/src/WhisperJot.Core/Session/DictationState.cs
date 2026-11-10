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

namespace WhisperJot.Core.Session;

/// <summary>
/// Why a dictation session ended unsuccessfully. Copy for each case lives with
/// the failure matrix (docs/design/product-reliability.md, F1–F24).
/// </summary>
public enum DictationFailure
{
    /// <summary>Audio engine failed to start or died.</summary>
    Audio,
    /// <summary>No input device exists at all.</summary>
    NoMicrophone,
    /// <summary>Zero buffers captured (F21); never shown as an empty transcript.</summary>
    NoAudio,
    /// <summary>Transport-level failure after the silent retry (F1/F2/F6/F7/F8).</summary>
    Network,
    /// <summary>The key is invalid or revoked (F4/F19).</summary>
    Auth,
    /// <summary>The key is fine but the model is gated or renamed.</summary>
    ModelAccess,
    /// <summary>Permanent request failure.</summary>
    BadRequest,
    /// <summary>Per-minute throttle; clears on its own and is retryable from History.</summary>
    RateLimited,
    /// <summary>A hard (daily) quota (F5).</summary>
    QuotaExhausted,
    /// <summary>Deadline exceeded per <c>TimeoutPolicy</c> (F7).</summary>
    Timeout,
    /// <summary>The on-device model failed or never answered; the service was never "unreachable".</summary>
    LocalModel,
    /// <summary>The validation gate failed even after the verbatim retry (F9a/F10).</summary>
    Validation,
    /// <summary>The API refused via a safety block (F12).</summary>
    SafetyBlocked,
    /// <summary>Disk write failure (F22).</summary>
    Storage,
}

/// <summary>Terminal outcome of a session that produced (or deliberately kept) its audio.</summary>
public enum DictationOutcome
{
    /// <summary>Text landed at the cursor via the insertion ladder.</summary>
    Inserted,
    /// <summary>Focus changed mid-flight; the user was offered a chip instead of a blind paste (F17).</summary>
    AwaitingChip,
    /// <summary>Ladder exhausted; text left on the clipboard with a visible hint (F16).</summary>
    CopiedToClipboard,
    /// <summary>A secure field was focused at insert time; the text lives in History only (F18).</summary>
    HeldForSecureField,
    /// <summary>Offline or transient failure; the recording is queued for automatic retry (F1).</summary>
    QueuedForRetry,
    /// <summary>Silence-only audio (F9b); kept in History, no error theatrics.</summary>
    Silent,
}

/// <summary>Why a session ended with no speech. Only the pill's sentence differs.</summary>
public enum SilenceReason
{
    /// <summary>Genuinely quiet: a held key in a quiet room, or a muted mic.</summary>
    NoSpeech,
    /// <summary>A loud room with nothing rising above it. The recording is kept.</summary>
    TooNoisy,
}

/// <summary>
/// One dictation session's lifecycle. The coordinator may run several sessions
/// at once (one recording plus some in flight); each steps through this
/// machine independently, keyed by its id.
/// </summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1034:Nested types should not be visible",
    Justification = "A closed hierarchy (C#'s discriminated-union idiom, mirroring the Swift enum): DictationState.X reads as a case, and the cases' plain names would collide at namespace level.")]
public abstract record DictationState
{
    private DictationState()
    {
    }

    /// <summary>No session.</summary>
    public sealed record Idle : DictationState;

    /// <summary>Hotkey went down: session folder created, audio engine starting.</summary>
    public sealed record Warming : DictationState;

    /// <summary>Capturing; <paramref name="Locked"/> is hands-free mode.</summary>
    public sealed record Recording(bool Locked) : DictationState;

    /// <summary>Key released: engine stopping, audio flushed to disk.</summary>
    public sealed record Finalizing : DictationState;

    /// <summary>Waiting for the transcription service.</summary>
    public sealed record Transcribing : DictationState;

    /// <summary>Running the insertion ladder.</summary>
    public sealed record Inserting : DictationState;

    /// <summary>Ended with an outcome the user can act on.</summary>
    public sealed record Done(DictationOutcome Outcome) : DictationState;

    /// <summary>The user cancelled, or the press was an accident.</summary>
    public sealed record Cancelled : DictationState;

    /// <summary>Ended with an error the user is told about.</summary>
    public sealed record Failed(DictationFailure Failure) : DictationState;

    /// <summary>The session has ended and no event moves it again.</summary>
    public bool IsTerminal => this is Done or Cancelled or Failed;

    /// <summary>No session is running: idle, or the last one has ended.</summary>
    public bool IsAtRest => this is Idle || IsTerminal;
}

/// <summary>Everything that can happen to a session, from the hotkey, audio, transcription and insertion layers.</summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1034:Nested types should not be visible",
    Justification = "A closed hierarchy (C#'s discriminated-union idiom, mirroring the Swift enum): DictationEvent.X reads as a case, and the cases' plain names would collide at namespace level.")]
public abstract record DictationEvent
{
    private DictationEvent()
    {
    }

    /// <summary>The hotkey went down.</summary>
    public sealed record HotkeyBegin : DictationEvent;

    /// <summary>Switch to hands-free recording.</summary>
    public sealed record LockIn : DictationEvent;

    /// <summary>Stop recording and transcribe (the hotkey's <c>Finalize</c> intent).</summary>
    public sealed record StopRecording : DictationEvent;

    /// <summary>Esc, or the pill's cancel.</summary>
    public sealed record Cancel : DictationEvent;

    /// <summary>A non-modifier key was typed within the interruption window: an accidental chord.</summary>
    public sealed record AbortAccidental : DictationEvent;

    /// <summary>The audio engine is capturing.</summary>
    public sealed record EngineStarted : DictationEvent;

    /// <summary>The audio engine failed to start or died.</summary>
    public sealed record EngineFailed(DictationFailure Failure) : DictationEvent;

    /// <summary>The audio is complete on disk.</summary>
    public sealed record AudioFinalized : DictationEvent;

    /// <summary>The engine delivered no audio at all.</summary>
    public sealed record NoAudioCaptured : DictationEvent;

    /// <summary>The audio held no speech.</summary>
    public sealed record SilenceOnly : DictationEvent;

    /// <summary>A transcript is ready to insert.</summary>
    public sealed record TranscriptReady : DictationEvent;

    /// <summary>Transcription failed for good.</summary>
    public sealed record TranscriptFailed(DictationFailure Failure) : DictationEvent;

    /// <summary>Transcription failed transiently; the recording waits in the retry queue.</summary>
    public sealed record QueuedForRetry : DictationEvent;

    /// <summary>The text landed at the cursor.</summary>
    public sealed record Inserted : DictationEvent;

    /// <summary>The ladder ran out; the text is on the clipboard.</summary>
    public sealed record InsertionFellBackToClipboard : DictationEvent;

    /// <summary>The foreground window changed mid-flight.</summary>
    public sealed record FrontmostChangedAwaitingChip : DictationEvent;

    /// <summary>A secure field had focus.</summary>
    public sealed record InsertionBlockedSecure : DictationEvent;
}
