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

namespace WhisperJot.Core.Hotkey;

/// <summary>What the hotkey layer asks the session coordinator to do.</summary>
public enum HotkeyIntent
{
    /// <summary>Key went down: start recording now, before the press is classified.</summary>
    Begin,
    /// <summary>Hands-free gesture recognised: keep recording after release.</summary>
    LockIn,
    /// <summary>Hold released, or stop pressed while locked: finalize and transcribe.</summary>
    Finalize,
    /// <summary>Esc: cancel the session (audio is still kept per the retention policy).</summary>
    Cancel,
    /// <summary>A single short tap: cancel quietly and coach "hold to talk" (never an error sound).</summary>
    ShortTapHint,
    /// <summary>Another key was typed within the interruption window: an accidental chord, cancelled silently.</summary>
    AbortAccidental,
}

/// <summary>Timing constants for the hotkey grammar.</summary>
public static class HotkeyTuning
{
    /// <summary>A press shorter than this is a tap; at or above it is a hold (push-to-talk).</summary>
    public static readonly TimeSpan HoldThreshold = TimeSpan.FromSeconds(0.30);

    /// <summary>
    /// Max gap between the first tap's release and the second tap's press for a
    /// double-tap. The gesture is opt-in; the timing-free hands-free path is
    /// Space-while-holding.
    /// </summary>
    public static readonly TimeSpan DoubleTapWindow = TimeSpan.FromSeconds(0.50);

    /// <summary>A non-hotkey keystroke this soon after the session starts aborts it as accidental.</summary>
    public static readonly TimeSpan InterruptionWindow = TimeSpan.FromSeconds(1.0);

    /// <summary>
    /// With a modifier as the dictation key, Space is also half of a system chord
    /// (Ctrl+Space switches input method, Alt+Space opens the window menu). Those
    /// are typed fast, so Space only means "lock" once the key has been held this
    /// long; sooner, it passes through and the press aborts as an accidental chord.
    /// </summary>
    public static readonly TimeSpan ModifierSpaceLockDelay = HoldThreshold;
}
