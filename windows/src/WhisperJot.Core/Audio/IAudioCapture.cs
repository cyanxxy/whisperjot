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

namespace WhisperJot.Core.Audio;

/// <summary>What a stopped capture produced.</summary>
/// <param name="FramesWritten">Samples on disk (one frame is one 16-bit mono sample).</param>
/// <param name="Duration">Audio length on disk.</param>
/// <param name="GapMarkers">
/// Offsets in the saved audio where a restart, device discontinuity, refused
/// write or incomplete drain may have left words out.
/// </param>
/// <param name="PeakLevel">
/// Peak metered level on the scale of <see cref="IAudioCapture.LevelChanged"/>.
/// Distinguishes "held the key in silence" from "spoke but the transcript came
/// back empty" (F9a vs F9b).
/// </param>
/// <param name="PeakIsTrustworthy">
/// False when nothing measured the loudness. Callers must then assume speech
/// and upload: a wasted request costs a fraction of a cent, a discarded
/// session costs the words.
/// </param>
public sealed record AudioCaptureResult(
    long FramesWritten,
    TimeSpan Duration,
    IReadOnlyList<double> GapMarkers,
    float PeakLevel = 1.0f,
    bool PeakIsTrustworthy = true)
{
    /// <summary>A packet was lost before the first successful write. A restart at zero alone is harmless.</summary>
    public bool LostOpeningAudio { get; init; }
}

/// <summary>
/// A microphone capture that writes 16 kHz mono s16le PCM straight to disk.
/// Events fire on arbitrary threads and must not block.
/// </summary>
public interface IAudioCapture
{
    /// <summary>
    /// The metered level (<see cref="AudioLevelCurve"/>), about ten times a second: the rate the
    /// coordinator's noise thresholds and trailing-capture timing assume.
    /// </summary>
    event EventHandler<AudioLevelEventArgs>? LevelChanged;

    /// <summary>The input device changed mid-recording (informational).</summary>
    event EventHandler<AudioCaptureMessageEventArgs>? DeviceChanged;

    /// <summary>
    /// Disk writes failed persistently (F22). Audio captured so far is kept;
    /// the coordinator should finalize early. Fires at most once.
    /// </summary>
    event EventHandler? WriteFailed;

    /// <summary>
    /// The engine died mid-recording and could not be revived. Audio up to the
    /// seam is kept; the coordinator finalizes with what exists, because a pill
    /// that keeps "listening" while nothing records is the worst kind of word
    /// loss. The argument describes the cause for the user. Fires at most once.
    /// </summary>
    event EventHandler<AudioCaptureMessageEventArgs>? EngineDied;

    /// <summary>
    /// Starts capturing into <paramref name="pcmPath"/>, completing once the
    /// device is open. Opening can take hundreds of milliseconds (a Bluetooth
    /// headset renegotiating), so it never blocks the caller's thread. Faults
    /// with <see cref="AudioCaptureException"/> when no engine could start.
    /// </summary>
    /// <param name="pcmPath">The session's master recording.</param>
    /// <param name="pcmSink">
    /// Receives every buffer after it has been written to disk, so "audio is on
    /// disk before any network I/O" holds per chunk. It runs on the writer
    /// thread: it must not block.
    /// </param>
    /// <param name="cancellationToken">Cancels a pending open; the engine still needs StopAsync.</param>
    Task StartAsync(string pcmPath, Action<ReadOnlyMemory<byte>>? pcmSink = null, CancellationToken cancellationToken = default);

    /// <summary>
    /// Stops, closes the file and releases the device, first draining the
    /// in-flight buffer so the tail of the last word is kept. Safe to call once,
    /// including after a failed <see cref="StartAsync"/>.
    /// </summary>
    Task<AudioCaptureResult> StopAsync();
}

/// <summary>The capture engine could not start.</summary>
public sealed class AudioCaptureException : Exception
{
    /// <summary>Creates the exception.</summary>
    public AudioCaptureException(AudioCaptureError error, string message, Exception? innerException = null)
        : base(message, innerException)
    {
        Error = error;
    }

    /// <summary>Creates a generic engine failure.</summary>
    public AudioCaptureException()
        : this(AudioCaptureError.EngineFailed, "The audio engine failed.")
    {
    }

    /// <summary>Creates a generic engine failure with a message.</summary>
    public AudioCaptureException(string message)
        : this(AudioCaptureError.EngineFailed, message)
    {
    }

    /// <summary>Creates a generic engine failure with a message and cause.</summary>
    public AudioCaptureException(string message, Exception innerException)
        : this(AudioCaptureError.EngineFailed, message, innerException)
    {
    }

    /// <summary>Why the engine could not start.</summary>
    public AudioCaptureError Error { get; }
}

/// <summary>Why a capture could not start.</summary>
public enum AudioCaptureError
{
    /// <summary>There is no input device at all.</summary>
    NoMicrophone,
    /// <summary>The user or policy denied microphone access.</summary>
    AccessDenied,
    /// <summary>The device exists but the engine failed.</summary>
    EngineFailed,
    /// <summary>The recording file could not be created.</summary>
    Storage,
}

/// <summary>A new microphone meter reading.</summary>
public sealed class AudioLevelEventArgs(float level) : EventArgs
{
    /// <summary>The level, 0 to 1.</summary>
    public float Level { get; } = level;
}

/// <summary>Something about the capture the user should know.</summary>
public sealed class AudioCaptureMessageEventArgs(string message) : EventArgs
{
    /// <summary>A short, user-facing sentence.</summary>
    public string Message { get; } = message;
}
