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

internal enum PasteResult { Posted, Unavailable, Interrupted, SecureField }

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
    private bool _writing;

    internal uint SequenceNumber => _clipboard.SequenceNumber;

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
        (await TryPasteAsync(text, chord, static () => Task.FromResult(FocusVerdict.InTarget), cancellationToken)).Result
            == PasteResult.Posted;

    internal async Task<(PasteResult Result, uint Sequence)> TryPasteAsync(string text, PasteChord chord,
        Func<Task<FocusVerdict>> inspect, CancellationToken cancellationToken)
    {
        var marker = Guid.NewGuid().ToString("N");
        var write = await ReplaceAsync(text, marker, expected: null, cancellationToken);
        if (!write.Written)
        {
            return (write.Sequence == 0 ? PasteResult.Interrupted : PasteResult.Unavailable, write.Sequence);
        }

        // A later paste can take over while focus is checked or the keys
        // are released. Its snapshot and timer belong to that paste alone.
        var ours = _pending;
        try
        {
            var verdict = await inspect();
            cancellationToken.ThrowIfCancellationRequested();
            if (verdict == FocusVerdict.SecureField)
            {
                return (PasteResult.SecureField, write.Sequence);
            }
            if (verdict != FocusVerdict.InTarget || !StillOurs())
            {
                return (PasteResult.Interrupted, write.Sequence);
            }
            if (await _keyboard.PressPasteAsync(chord, cancellationToken))
            {
                return (PasteResult.Posted, write.Sequence);
            }
            return (StillOurs() ? PasteResult.Unavailable : PasteResult.Interrupted, write.Sequence);
        }
        finally
        {
            if (ours is not null && ours.Marker == marker && ReferenceEquals(_pending, ours) && !_writing)
            {
                ScheduleRestore(ours);
            }
        }

        bool StillOurs() => !_writing && ours?.Marker == marker && ReferenceEquals(_pending, ours)
            && SequenceNumber == write.Sequence;
    }

    /// <summary>Copies the text to stay, reporting success only for the revision we wrote.</summary>
    public Task<bool> CopyOnlyAsync(string text, CancellationToken cancellationToken = default) =>
        CopyIfCurrentAsync(text, expected: null, cancellationToken);

    internal async Task<bool> CopyIfCurrentAsync(string text, uint? expected, CancellationToken cancellationToken) =>
        (await ReplaceAsync(text, marker: null, expected, cancellationToken)).Written;

    // Zero is never proof of ownership (GetClipboardSequenceNumber, Microsoft
    // Learn, 2026-12-30). On refusal, return the revision a fallback may still
    // replace, including a new revision produced by our own rollback.
    private async Task<ClipboardWrite> ReplaceAsync(string text, string? marker, uint? expected,
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_writing || string.IsNullOrEmpty(text))
        {
            return default;
        }
        var revision = SequenceNumber;
        if (revision == 0 || (expected.HasValue && expected != revision))
        {
            return default;
        }
        _writing = true;
        CancelRestore();
        var carried = _pending?.Sequence == revision ? _pending : null;
        _pending = null;
        try
        {
            ClipboardContents snapshot;
            if (carried is not null)
            {
                snapshot = carried.Snapshot;
            }
            else
            {
                var current = await _clipboard.ReadIfCurrentAsync(revision, cancellationToken);
                if (current is null)
                {
                    return Refused(revision);
                }
                // Lazy formats can render during this open. A fallback tied to
                // an earlier attempt may only replace that exact revision.
                revision = current.Sequence;
                if (revision == 0 || (expected.HasValue && expected != revision))
                {
                    return default;
                }
                snapshot = current.SessionMarker is null ? current : ClipboardContents.Empty;
            }
            cancellationToken.ThrowIfCancellationRequested();
            var result = await _clipboard.WriteIfCurrentAsync(text, marker, revision, snapshot, cancellationToken);
            if (result is not { Written: true } write)
            {
                return Refused(result?.Sequence ?? revision);
            }
            carried = null;
            if (write.Sequence == 0 || SequenceNumber != write.Sequence)
            {
                return default;
            }
            if (marker is not null)
            {
                _pending = new PendingRestore(snapshot, write.Sequence, marker);
            }
            return write;
        }
        finally
        {
            _writing = false;
            if (carried is not null && carried.Sequence == SequenceNumber)
            {
                ScheduleRestore(carried);
            }
        }

        ClipboardWrite Refused(uint sequence) => sequence == SequenceNumber ? new(false, sequence) : default;
    }

    private void ScheduleRestore(PendingRestore restore)
    {
        CancelRestore();
        _pending = restore;
        _restore = new CancellationTokenSource();
        RestoreTask = RestoreAfterDelayAsync(restore, _restore.Token);
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "A fire-and-forget restore must reach a terminal state; any clipboard failure is logged, never left as an unobserved task exception.")]
    private async Task RestoreAfterDelayAsync(PendingRestore pending, CancellationToken token)
    {
        try
        {
            // The platform already retries a briefly busy open. Give a longer
            // lock one more chance, then keep the snapshot for the next paste.
            for (var attempt = 0; attempt < 2; attempt++)
            {
                await Task.Delay(RestoreDelay, _time, token);
                if (!ReferenceEquals(_pending, pending) || token.IsCancellationRequested)
                {
                    return;
                }
                var restored = await _clipboard.RestoreAsync(pending.Snapshot, pending.Sequence, pending.Marker, token);
                if (token.IsCancellationRequested || !ReferenceEquals(_pending, pending))
                {
                    return;
                }
                if (restored || SequenceNumber != pending.Sequence)
                {
                    _pending = null;
                    return;
                }
            }
            Log.RestoreBusy(_log);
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
    public void Dispose()
    {
        CancelRestore();
        _pending = null;
    }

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
        [LoggerMessage(Level = LogLevel.Warning, Message = "Clipboard restore refused twice, keeping the snapshot for the next paste")]
        public static partial void RestoreBusy(ILogger logger);

        [LoggerMessage(Level = LogLevel.Warning, Message = "The clipboard could not be given back; the transcript stays on it")]
        public static partial void RestoreFailed(ILogger logger, Exception exception);
    }
}
