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

namespace WhisperJot.Core.Insertion;

/// <summary>Where keyboard focus really is, compared with where the user started dictating.</summary>
public enum FocusVerdict
{
    /// <summary>A focused element inside the target process.</summary>
    InTarget,
    /// <summary>
    /// Proven focus theft: the focused element belongs to another process (a
    /// launcher, a notification). A blind paste would go to the thief.
    /// </summary>
    Elsewhere,
    /// <summary>Nobody could say who owns focus; a keystroke would be blind.</summary>
    Unknown,
    /// <summary>The focused element is a password field: no insert, no paste, no clipboard.</summary>
    SecureField,
}

/// <summary>Asks the accessibility layer where focus is. Must answer within a bounded time.</summary>
public interface IFocusInspector
{
    /// <summary>Inspects focus against the session's target.</summary>
    Task<FocusVerdict> InspectAsync(DictationContext context, CancellationToken cancellationToken);
}

/// <summary>The keyboard as the user's hands hold it.</summary>
public interface IKeyboardState
{
    /// <summary>
    /// Whether Ctrl, Alt, Shift or Win is physically down now. Synthesized
    /// keys combine with them: typed text with Alt down drives the menu bar,
    /// with Ctrl down it becomes shortcuts, and a paste becomes another chord.
    /// </summary>
    bool ModifierHeld { get; }
}

/// <summary>The foreground window, as the window manager reports it.</summary>
public interface IForegroundWindow
{
    /// <summary>The foreground window's process, or null when there is none (a secure desktop, a lock screen).</summary>
    int? ProcessId { get; }

    /// <summary>Identity of the foreground window, including changes within one process.</summary>
    long WindowId { get; }

    /// <summary>The app in front now, as a dictation context; empty when there is none.</summary>
    DictationContext Current { get; }

    /// <summary>
    /// Whether keystrokes this process synthesizes can reach the foreground
    /// window. Windows drops input sent to a more privileged (elevated) window
    /// without an error, so a "successful" paste would be a silent loss.
    /// </summary>
    bool AcceptsSyntheticInput { get; }

    /// <summary>
    /// Whether the window in front is part of the Windows shell that takes no
    /// text (<see cref="ShellSurface"/>). Keys sent there are lost without an error.
    /// </summary>
    bool IsShellSurface { get; }
}

/// <summary>Synthesized keystrokes, tagged so the app's own keyboard hook ignores them.</summary>
public interface IKeyboardOutput
{
    /// <summary>
    /// Types <paramref name="text"/> as Unicode characters, each line break as
    /// Shift+Enter (a new line, never a send in chat apps). Returns how many
    /// characters the OS accepted: fewer than the whole string means that many
    /// are already in the app, so the caller must not insert the text again.
    /// </summary>
    Task<int> TypeTextAsync(string text, Func<bool> stillTarget, CancellationToken cancellationToken);

    /// <summary>
    /// Presses <paramref name="chord"/>. Returns whether the keystroke reached the OS, not whether
    /// the app pasted: there is no receipt. A release that cannot be sent is
    /// retried rather than reported as a failed paste — the keys are already
    /// delivered, and insisting otherwise puts the text in twice.
    /// </summary>
    Task<bool> PressPasteAsync(PasteChord chord, CancellationToken cancellationToken);
}

/// <summary>One clipboard format and its bytes.</summary>
/// <param name="Format">The platform's format id.</param>
/// <param name="Data">The contents.</param>
public sealed record ClipboardFormatData(uint Format, ReadOnlyMemory<byte> Data);

/// <summary>What was on the clipboard.</summary>
/// <param name="Formats">Every format that could be captured.</param>
/// <param name="SessionMarker">
/// The marker this app stamps on transcripts it pastes, if the contents are one
/// of ours: never snapshot our own transcript as "the user's clipboard".
/// </param>
/// <param name="Sequence">Revision after reading all formats, before closing the clipboard.</param>
public sealed record ClipboardContents(IReadOnlyList<ClipboardFormatData> Formats, string? SessionMarker = null, uint Sequence = 0)
{
    /// <summary>An empty clipboard: restoring it empties the clipboard, which is what the user had.</summary>
    public static ClipboardContents Empty { get; } = new([]);
}

/// <summary>The result and revision observed before releasing the clipboard.</summary>
public readonly record struct ClipboardWrite(bool Written, uint Sequence);

/// <summary>The system clipboard.</summary>
public interface IClipboard
{
    /// <summary>Changes whenever anything writes the clipboard.</summary>
    uint SequenceNumber { get; }

    /// <summary>
    /// The current contents, or null when the clipboard could not be opened.
    /// Another app can hold it for a moment, so opening retries without blocking.
    /// </summary>
    Task<ClipboardContents?> ReadAsync(CancellationToken cancellationToken = default);

    /// <summary>
    /// Replaces the contents with <paramref name="text"/>, kept out of Windows
    /// clipboard history and the cloud clipboard. <paramref name="sessionMarker"/>
    /// tags a transcript that is only there for a paste and will be restored.
    /// </summary>
    Task<bool> WriteTextAsync(string text, string? sessionMarker, CancellationToken cancellationToken = default);

    /// <summary>Write only over the expected revision. Return null if busy or changed.
    /// A partial write is rolled back to the snapshot before closing the clipboard.</summary>
    Task<ClipboardWrite?> WriteIfCurrentAsync(string text, string marker, uint expected,
        ClipboardContents snapshot, CancellationToken cancellationToken);

    /// <summary>Restores only if the sequence and marker still match, checked within the same open.</summary>
    Task<bool> RestoreAsync(ClipboardContents contents, uint sequence, string marker, CancellationToken cancellationToken = default);
}
