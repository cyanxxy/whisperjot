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

using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;

namespace WhisperJot.Core.Insertion;

internal enum PasteResult { Posted, Unavailable, Interrupted }

/// <summary>
/// Pastes through the clipboard and then gives the user their clipboard back.
/// One per process: the pending restore is the only copy of the user's real
/// clipboard while a transcript sits on it, and a second instance would
/// snapshot the transcript instead and wipe it. Owner-thread only.
/// </summary>
public sealed partial class ClipboardPaster : IDisposable
{
    /// <summary>Slow apps read the clipboard late; restoring sooner pastes the user's old clipboard.</summary>
    public static readonly TimeSpan RestoreDelay = TimeSpan.FromSeconds(1);

    private readonly IClipboard _clipboard;
    private readonly IKeyboardOutput _keyboard;
    private readonly TimeProvider _time;
    private readonly ILogger _log;

    /// <summary>
    /// The user's clipboard as it was before our first unrestored write, and the
    /// sequence number our latest write produced. Survives a back-to-back paste:
    /// the second carries it forward instead of snapshotting our own transcript,
    /// which used to empty the clipboard after two quick dictations.
    /// </summary>
    private PendingRestore? _pending;

    private CancellationTokenSource? _restore;

    /// <summary>Creates the process's paster.</summary>
    public ClipboardPaster(IClipboard clipboard, IKeyboardOutput keyboard, TimeProvider time, ILogger? logger = null)
    {
        _clipboard = clipboard;
        _keyboard = keyboard;
        _time = time;
        _log = logger ?? NullLogger.Instance;
    }

    /// <summary>The pending restore, for tests and for quitting cleanly.</summary>
    public Task RestoreTask { get; private set; } = Task.CompletedTask;

    /// <summary>
    /// Puts <paramref name="text"/> on the clipboard and presses <paramref name="chord"/>. Returns
    /// once the keystroke is sent: the restore runs in the background, so the
    /// session is not pinned in "inserting" for a second after the text landed.
    /// True means the keystroke was sent; there is no receipt that the app pasted,
    /// and the text stays recoverable from History.
    /// </summary>
    public async Task<bool> PasteAsync(string text, PasteChord chord, CancellationToken cancellationToken) =>
        await TryPasteAsync(text, chord, static () => true, cancellationToken) == PasteResult.Posted;

    internal async Task<PasteResult> TryPasteAsync(string text, PasteChord chord, Func<bool> stillTarget, CancellationToken cancellationToken)
    {
        uint expected;
        var carried = CarriedRestore();
        CancelRestore();
        ClipboardContents snapshot;
        if (carried is not null)
        {
            snapshot = carried.Snapshot;
            expected = carried.Sequence;
        }
        else
        {
            var current = await _clipboard.ReadAsync(cancellationToken);
            if (current is null)
            {
                // The clipboard is locked by another app. Pasting would destroy
                // contents we could not save; leave the decision to the caller.
                return PasteResult.Unavailable;
            }
            expected = current.Sequence;
            snapshot = current.SessionMarker is null ? current : ClipboardContents.Empty;
        }

        var marker = Guid.NewGuid().ToString("N");
        var result = await _clipboard.WriteIfCurrentAsync(text, marker, expected, snapshot, cancellationToken);
        if (result is not { Written: true, Sequence: var ours })
        {
            KeepRestoring(carried);
            // A rollback changes the sequence too. Only a competing write
            // should suppress the typing fallback.
            return (result?.Sequence ?? expected) == _clipboard.SequenceNumber
                ? PasteResult.Unavailable : PasteResult.Interrupted;
        }
        if (ours == 0 || _clipboard.SequenceNumber != ours)
        {
            _pending = null;
            return PasteResult.Interrupted;
        }
        if (!stillTarget())
        {
            ScheduleRestore(new PendingRestore(snapshot, ours, marker));
            return PasteResult.Interrupted;
        }
        var pressed = await _keyboard.PressPasteAsync(chord, cancellationToken);
        // The restore is scheduled whether or not the keystroke went out: the
        // transcript is on the clipboard either way, and the user's own contents
        // must come back however the words end up reaching the app. If nothing
        // else works, the ladder's last rung re-copies the transcript to stay.
        ScheduleRestore(new PendingRestore(snapshot, ours, marker));
        return pressed ? PasteResult.Posted : PasteResult.Unavailable;
    }

    /// <summary>
    /// Puts <paramref name="text"/> on the clipboard to stay: the clipboard
    /// fallback and the focus-changed path ("Copied — press Ctrl+V").
    /// </summary>
    public async Task<bool> CopyOnlyAsync(string text, CancellationToken cancellationToken = default)
    {
        var carried = CarriedRestore();
        CancelRestore();
        if (!await _clipboard.WriteTextAsync(text, sessionMarker: null, cancellationToken))
        {
            KeepRestoring(carried);
            return false;
        }
        _pending = null;
        return true;
    }

    /// <summary>
    /// The restore still owed when our previous transcript is on the clipboard
    /// and that restore has not run: the user's real clipboard is the one it holds.
    /// </summary>
    private PendingRestore? CarriedRestore() =>
        _pending is { } pending && _clipboard.SequenceNumber == pending.Sequence ? pending : null;

    /// <summary>
    /// Our write was refused, so the previous transcript is still on the
    /// clipboard and the restore just cancelled is the only copy of the user's
    /// clipboard: it is put back on its timer rather than dropped.
    /// </summary>
    private void KeepRestoring(PendingRestore? carried)
    {
        if (carried is null)
        {
            _pending = null;
            return;
        }
        ScheduleRestore(carried);
    }

    private void ScheduleRestore(PendingRestore restore)
    {
        _pending = restore;
        _restore = new CancellationTokenSource();
        RestoreTask = RestoreAfterDelayAsync(restore.Sequence, restore.Marker, _restore.Token);
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "A fire-and-forget restore must reach a terminal state; any clipboard failure is logged, never left as an unobserved task exception.")]
    private async Task RestoreAfterDelayAsync(uint ours, string marker, CancellationToken token)
    {
        try
        {
            await Task.Delay(RestoreDelay, _time, token);
            if (_pending is not { } pending || pending.Sequence != ours)
            {
                return;
            }
            await _clipboard.RestoreAsync(pending.Snapshot, ours, marker, token);
            if (_pending == pending && !token.IsCancellationRequested)
            {
                _pending = null;
            }
        }
        catch (OperationCanceledException)
        {
            // A new paste or copy took over; the transcript stays on the clipboard.
        }
        catch (Exception e)
        {
            // Nobody awaits this task, so a clipboard that refuses to be read or
            // written must end here, logged: the transcript stays on the
            // clipboard, which is the safe end of the ladder anyway.
            Log.RestoreFailed(_log, e);
        }
    }

    /// <summary>Abandons a pending restore (quitting): the transcript stays on the clipboard rather than racing the exit.</summary>
    public void Dispose() => CancelRestore();

    private void CancelRestore()
    {
        _restore?.Cancel();
        _restore?.Dispose();
        _restore = null;
    }

    /// <summary>
    /// The user's clipboard as it was before our first unrestored write, and the
    /// sequence number and marker of our latest write.
    /// </summary>
    private sealed record PendingRestore(ClipboardContents Snapshot, uint Sequence, string Marker);

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Warning, Message = "The clipboard could not be given back; the transcript stays on it")]
        public static partial void RestoreFailed(ILogger logger, Exception exception);
    }
}
