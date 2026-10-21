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

namespace WhisperJot.Core.Insertion;

/// <summary>
/// Pastes through the clipboard and then gives the user their clipboard back.
/// One per process: the pending restore is the only copy of the user's real
/// clipboard while a transcript sits on it, and a second instance would
/// snapshot the transcript instead and wipe it. Owner-thread only.
/// </summary>
public sealed class ClipboardPaster : IDisposable
{
    /// <summary>Slow apps read the clipboard late; restoring sooner pastes the user's old clipboard.</summary>
    public static readonly TimeSpan RestoreDelay = TimeSpan.FromSeconds(1);

    private readonly IClipboard _clipboard;
    private readonly IKeyboardOutput _keyboard;
    private readonly TimeProvider _time;

    /// <summary>
    /// The user's clipboard as it was before our first unrestored write, and the
    /// sequence number our latest write produced. Survives a back-to-back paste:
    /// the second carries it forward instead of snapshotting our own transcript,
    /// which used to empty the clipboard after two quick dictations.
    /// </summary>
    private (ClipboardContents Snapshot, uint Sequence)? _pending;

    private CancellationTokenSource? _restore;

    /// <summary>Creates the process's paster.</summary>
    public ClipboardPaster(IClipboard clipboard, IKeyboardOutput keyboard, TimeProvider time)
    {
        _clipboard = clipboard;
        _keyboard = keyboard;
        _time = time;
    }

    /// <summary>The pending restore, for tests and for quitting cleanly.</summary>
    public Task RestoreTask { get; private set; } = Task.CompletedTask;

    /// <summary>
    /// Puts <paramref name="text"/> on the clipboard and presses Ctrl+V. Returns
    /// once the keystroke is sent: the restore runs in the background, so the
    /// session is not pinned in "inserting" for a second after the text landed.
    /// True means the keystroke was sent; there is no receipt that the app pasted,
    /// and the text stays recoverable from History.
    /// </summary>
    public async Task<bool> PasteAsync(string text, CancellationToken cancellationToken)
    {
        CancelRestore();
        ClipboardContents snapshot;
        if (_pending is { } pending && _clipboard.SequenceNumber == pending.Sequence)
        {
            // Our previous transcript is still on the clipboard and its restore
            // never ran: the user's real clipboard is the one it held.
            snapshot = pending.Snapshot;
        }
        else
        {
            var current = await _clipboard.ReadAsync(cancellationToken);
            if (current is null)
            {
                // The clipboard is locked by another app. Pasting would destroy
                // contents we could not save; leave the decision to the caller.
                return false;
            }
            snapshot = current.SessionMarker is null ? current : ClipboardContents.Empty;
        }
        _pending = null;

        var marker = Guid.NewGuid().ToString("N");
        if (!await _clipboard.WriteTextAsync(text, marker, cancellationToken))
        {
            return false;
        }
        var ours = _clipboard.SequenceNumber;
        if (!await _keyboard.PressPasteAsync(cancellationToken))
        {
            // The text stays on the clipboard: it is the fallback content.
            return false;
        }

        _pending = (snapshot, ours);
        _restore = new CancellationTokenSource();
        RestoreTask = RestoreAfterDelayAsync(ours, marker, _restore.Token);
        return true;
    }

    /// <summary>
    /// Puts <paramref name="text"/> on the clipboard to stay: the clipboard
    /// fallback and the focus-changed path ("Copied — press Ctrl+V").
    /// </summary>
    public Task<bool> CopyOnlyAsync(string text, CancellationToken cancellationToken = default)
    {
        CancelRestore();
        _pending = null;
        return _clipboard.WriteTextAsync(text, sessionMarker: null, cancellationToken);
    }

    private async Task RestoreAfterDelayAsync(uint ours, string marker, CancellationToken token)
    {
        try
        {
            await Task.Delay(RestoreDelay, _time, token);
            if (_pending is not { } pending || pending.Sequence != ours)
            {
                return;
            }
            _pending = null;
            // Restore only if nothing touched the clipboard since our write: a copy
            // the user made in the meantime wins.
            if (_clipboard.SequenceNumber == ours && (await _clipboard.ReadAsync(token))?.SessionMarker == marker)
            {
                await _clipboard.RestoreAsync(pending.Snapshot, token);
            }
        }
        catch (OperationCanceledException)
        {
            // A new paste or copy took over; the transcript stays on the clipboard.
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
}
