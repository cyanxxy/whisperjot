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

using System.Collections.Concurrent;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.Memory;
using Windows.Win32.System.Ole;
using Windows.Win32.UI.WindowsAndMessaging;
using WhisperJot.Core.Insertion;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// The Windows clipboard. Transcripts written here are kept out of clipboard
/// history (Win+V) and the cloud clipboard. Callable from any one thread at a
/// time (in practice the coordinator's owner thread); the clipboard itself is
/// only ever touched on the owner window's thread.
/// </summary>
/// <remarks>
/// <para>
/// A snapshot keeps every format whose data is plain memory. Formats held as
/// GDI objects (bitmaps, metafiles, palettes) or private handles cannot be
/// copied generically and are lost on restore; images copied from most apps
/// also carry a memory-based DIB, which is kept.
/// </para>
/// <para>
/// SetClipboardData needs an owner window, and the owner receives synchronous
/// messages from other apps (WM_DESTROYCLIPBOARD when they empty the clipboard).
/// An owner on a thread that never pumps would stall their Ctrl+C, so the window
/// lives on a small thread of its own that does nothing but pump.
/// </para>
/// <para>
/// Every clipboard call runs on that thread too, under a deadline. Reading a
/// format the copying app rendered lazily sends it WM_RENDERFORMAT, and
/// emptying the clipboard sends the previous owner WM_DESTROYCLIPBOARD; both
/// wait for that app. Run on the caller's thread, which is the UI thread, a
/// hung app there froze the whole app: no hotkey, no pill.
/// </para>
/// </remarks>
public sealed partial class Win32Clipboard : IClipboard, IDisposable
{
    /// <summary>Longer than any healthy clipboard call; past it the app holding the clipboard is not answering.</summary>
    private static readonly TimeSpan OperationDeadline = TimeSpan.FromSeconds(2);

    private const uint RunMessage = PInvoke.WM_APP + 1;

    private const int OpenAttempts = 10;
    private static readonly TimeSpan OpenRetryGap = TimeSpan.FromMilliseconds(10);

    // Registered formats documented for clipboard managers and clipboard history.
    private static readonly uint s_markerFormat = PInvoke.RegisterClipboardFormat("WhisperJot.SessionMarker");
    private static readonly uint s_excludeFromMonitors = PInvoke.RegisterClipboardFormat("ExcludeClipboardContentFromMonitorProcessing");
    private static readonly uint s_allowHistory = PInvoke.RegisterClipboardFormat("CanIncludeInClipboardHistory");
    private static readonly uint s_allowCloud = PInvoke.RegisterClipboardFormat("CanUploadToCloudClipboard");

    private readonly TimeProvider _time;
    private readonly Thread _ownerThread;
    private readonly ConcurrentQueue<Action> _work = new();
    private readonly ILogger _log;
    private HWND _owner;
    private uint _ownerThreadId;

    /// <summary>Starts the owner window's thread and waits until the window exists.</summary>
    public Win32Clipboard(ILogger? logger = null, TimeProvider? time = null)
    {
        _time = time ?? TimeProvider.System;
        _log = logger ?? NullLogger.Instance;
        using var ready = new ManualResetEventSlim();
        var error = 0;
        _ownerThread = new Thread(() => PumpOwnerWindow(ready, code => error = code))
        {
            IsBackground = true,
            Name = "WhisperJot clipboard owner",
        };
        _ownerThread.Start();
        ready.Wait();
        if (_owner.IsNull)
        {
            throw new Win32Exception(error, "The clipboard window could not be created.");
        }
    }

    /// <inheritdoc/>
    public uint SequenceNumber => PInvoke.GetClipboardSequenceNumber();

    /// <inheritdoc/>
    public Task<ClipboardContents?> ReadIfCurrentAsync(uint expected, CancellationToken cancellationToken) =>
        // A copy during the retry gap wins. Only rendering inside our open
        // may advance the snapshot revision (Microsoft Learn, OpenClipboard
        // and GetClipboardSequenceNumber, 2026-12-30).
        WithClipboardAsync(_ => expected != 0 && SequenceNumber == expected ? ReadOpen() : null,
            whenLocked: null, cancellationToken);

    /// <inheritdoc/>
    public Task<ClipboardWrite?> WriteIfCurrentAsync(string text, string? marker, uint expected,
        ClipboardContents snapshot, CancellationToken cancellationToken) =>
        // OpenClipboard excludes competing writers. Capture the revision before
        // CloseClipboard lets a listener open it (Win32 clipboard docs, 2026-12-27).
        WithClipboardAsync<ClipboardWrite?>(commit =>
        {
            if (expected == 0 || SequenceNumber != expected)
            {
                return null;
            }
            if (!PInvoke.EmptyClipboard())
            {
                return new ClipboardWrite(false, SequenceNumber);
            }
            // EmptyClipboard may have waited on WM_DESTROYCLIPBOARD. Even
            // after SetClipboardData succeeds the caller can have given up.
            // Undo before CloseClipboard lets any other writer in (Microsoft
            // Learn, Clipboard Operations and SetClipboardData, 2026-12-30).
            var committed = false;
            try
            {
                var written = WriteTextOpen(text, marker);
                var revision = SequenceNumber;
                if (written && revision != 0 && commit())
                {
                    committed = true;
                    return new ClipboardWrite(true, revision);
                }
            }
            finally
            {
                if (!committed && !RestoreOpen(snapshot))
                {
                    Log.RollbackFailed(_log);
                }
            }
            return new ClipboardWrite(false, SequenceNumber);
        }, whenLocked: null, cancellationToken);

    /// <inheritdoc/>
    public Task<bool> RestoreAsync(ClipboardContents contents, uint sequence, string marker, CancellationToken cancellationToken = default) =>
        // OpenClipboard excludes other writers (Microsoft Learn, 2026-12-25).
        // Recheck inside the successful open, after any retries.
        WithClipboardAsync(_ => sequence != 0 && SequenceNumber == sequence && ReadString(s_markerFormat) == marker
            && RestoreOpen(contents), whenLocked: false, cancellationToken);

    private ClipboardContents? ReadOpen()
    {
        var formats = new List<ClipboardFormatData>();
        string? marker = null;
        for (var format = PInvoke.EnumClipboardFormats(0); format != 0; format = PInvoke.EnumClipboardFormats(format))
        {
            if (format == s_markerFormat)
            {
                marker = ReadString(format);
            }
            else if (IsMemoryFormat(format))
            {
                if (ReadBytes(format) is not { } data)
                {
                    return null;
                }
                formats.Add(new ClipboardFormatData(format, data));
            }
        }
        // Zero also signals failed enumeration (EnumClipboardFormats,
        // Microsoft Learn, 2026-12-30). Never replace an incomplete snapshot.
        if (Marshal.GetLastPInvokeError() != 0)
        {
            return null;
        }
        // Delayed formats can render during the read. Bind the snapshot to
        // the resulting revision (GetClipboardSequenceNumber, 2026-12-27).
        return new ClipboardContents(formats, marker, SequenceNumber);
    }

    private static bool WriteTextOpen(string text, string? sessionMarker)
    {
        // Never publish the text if any privacy format or the marker failed.
        return SetBytes(s_excludeFromMonitors, [0])
            && SetBytes(s_allowHistory, BitConverter.GetBytes(0))
            && SetBytes(s_allowCloud, BitConverter.GetBytes(0))
            && (sessionMarker is null || SetString(s_markerFormat, sessionMarker))
            && SetString((uint)CLIPBOARD_FORMAT.CF_UNICODETEXT, text)
            && (sessionMarker is null || ReadString(s_markerFormat) == sessionMarker)
            && ReadString((uint)CLIPBOARD_FORMAT.CF_UNICODETEXT) == text;
    }

    private static bool RestoreOpen(ClipboardContents contents)
    {
        if (!PInvoke.EmptyClipboard())
        {
            return false;
        }
        var all = true;
        foreach (var format in contents.Formats)
        {
            all &= SetBytes(format.Format, format.Data.Span);
        }
        return all;
    }

    /// <summary>Destroys the owner window and ends its thread.</summary>
    public void Dispose()
    {
        if (_ownerThreadId != 0)
        {
            PInvoke.PostThreadMessage(_ownerThreadId, PInvoke.WM_QUIT, default, default);
            _ownerThread.Join(TimeSpan.FromSeconds(2));
        }
    }

    private unsafe void PumpOwnerWindow(ManualResetEventSlim ready, Action<int> reportError)
    {
        MSG message;
        // Create the thread's message queue before anyone can post to it.
        PInvoke.PeekMessage(&message, HWND.Null, PInvoke.WM_USER, PInvoke.WM_USER, PEEK_MESSAGE_REMOVE_TYPE.PM_NOREMOVE);
        _owner = PInvoke.CreateWindowEx(0, "STATIC", null, 0, 0, 0, 0, 0, HWND.HWND_MESSAGE, null, null, null);
        if (_owner.IsNull)
        {
            reportError(Marshal.GetLastPInvokeError());
            ready.Set();
            return;
        }
        _ownerThreadId = PInvoke.GetCurrentThreadId();
        ready.Set();
        // Sent messages (WM_DESTROYCLIPBOARD and friends) are delivered inside GetMessage.
        while (PInvoke.GetMessage(&message, HWND.Null, 0, 0) > 0)
        {
            PInvoke.DispatchMessage(&message);
            // Every pass, not only on RunMessage: a wake lost to a full queue
            // must not strand a call until its deadline.
            while (_work.TryDequeue(out var work))
            {
                work();
            }
        }
        PInvoke.DestroyWindow(_owner);
    }

    /// <summary>
    /// Runs <paramref name="body"/> with the clipboard open. Another app can hold
    /// it for a moment, so opening retries briefly, awaiting between attempts
    /// rather than blocking the caller's (UI) thread. Each open, body and close
    /// runs as one piece on the owner thread: the clipboard belongs to the
    /// thread that opened it until it closes it.
    /// </summary>
    private async Task<T> WithClipboardAsync<T>(Func<Func<bool>, T> body, T whenLocked, CancellationToken cancellationToken)
    {
        for (var attempt = 0; attempt < OpenAttempts; attempt++)
        {
            var outcome = await OnOwnerThreadAsync(commit =>
            {
                if (!PInvoke.OpenClipboard(_owner))
                {
                    return (Opened: false, Value: whenLocked);
                }
                try
                {
                    return (Opened: true, Value: body(commit));
                }
                finally
                {
                    PInvoke.CloseClipboard();
                }
            }, cancellationToken);
            if (outcome is not { } done)
            {
                return whenLocked; // the app holding the clipboard is not answering
            }
            if (done.Opened)
            {
                return done.Value;
            }
            await Task.Delay(OpenRetryGap, _time, cancellationToken);
        }
        return whenLocked;
    }

    // A write claims the result while the clipboard is still open, then
    // publishes it after closing. A deadline or cancellation that wins the
    // same race instead forces rollback. A late exception is observed here.
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Escaping on the owner thread would end the process. Forward to the caller or log if it left.")]
    private async Task<TResult?> OnOwnerThreadAsync<TResult>(Func<Func<bool>, TResult> work, CancellationToken cancellationToken)
        where TResult : struct
    {
        var done = new TaskCompletionSource<TResult?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var settled = 0;
        bool Claim() => Interlocked.CompareExchange(ref settled, 1, 0) == 0;

        using var deadline = _time.CreateTimer(_ =>
        {
            if (Claim())
            {
                done.TrySetResult(null);
            }
        }, null, OperationDeadline, Timeout.InfiniteTimeSpan);
        using var cancel = cancellationToken.Register(() =>
        {
            if (Claim())
            {
                done.TrySetCanceled(cancellationToken);
            }
        });
        _work.Enqueue(() =>
        {
            if (Volatile.Read(ref settled) != 0)
            {
                return;
            }
            try
            {
                done.TrySetResult(work(Claim));
            }
            catch (Exception e)
            {
                if (!done.TrySetException(e))
                {
                    Log.LateFailure(_log, e);
                }
            }
        });
        PInvoke.PostThreadMessage(_ownerThreadId, RunMessage, default, default);
        var result = await done.Task.ConfigureAwait(false);
        if (!result.HasValue)
        {
            Log.OwnerNotAnswering(_log, OperationDeadline.TotalSeconds);
        }
        return result;
    }

    /// <summary>Whether a format's data is a memory block (and so can be copied byte for byte).</summary>
    private static bool IsMemoryFormat(uint format) => format switch
    {
        (uint)CLIPBOARD_FORMAT.CF_BITMAP or (uint)CLIPBOARD_FORMAT.CF_METAFILEPICT or (uint)CLIPBOARD_FORMAT.CF_PALETTE
            or (uint)CLIPBOARD_FORMAT.CF_ENHMETAFILE or (uint)CLIPBOARD_FORMAT.CF_OWNERDISPLAY
            or (uint)CLIPBOARD_FORMAT.CF_DSPBITMAP or (uint)CLIPBOARD_FORMAT.CF_DSPMETAFILEPICT
            or (uint)CLIPBOARD_FORMAT.CF_DSPENHMETAFILE => false,
        // Synthesized by Windows from CF_UNICODETEXT on restore.
        (uint)CLIPBOARD_FORMAT.CF_TEXT or (uint)CLIPBOARD_FORMAT.CF_OEMTEXT => false,
        >= (uint)CLIPBOARD_FORMAT.CF_PRIVATEFIRST and <= (uint)CLIPBOARD_FORMAT.CF_GDIOBJLAST => false,
        _ => true,
    };

    private static unsafe byte[]? ReadBytes(uint format)
    {
        var handle = (HGLOBAL)(nint)PInvoke.GetClipboardData(format).Value;
        if (handle.IsNull)
        {
            return null;
        }
        var size = PInvoke.GlobalSize(handle);
        var source = PInvoke.GlobalLock(handle);
        if (source is null)
        {
            return null;
        }
        try
        {
            return new ReadOnlySpan<byte>(source, checked((int)size)).ToArray();
        }
        finally
        {
            PInvoke.GlobalUnlock(handle);
        }
    }

    private static string? ReadString(uint format)
    {
        if (ReadBytes(format) is not { } bytes)
        {
            return null;
        }
        // GlobalSize can include padding past the UTF-16 terminator.
        var chars = MemoryMarshal.Cast<byte, char>(bytes);
        var end = chars.IndexOf('\0');
        return (end < 0 ? chars : chars[..end]).ToString();
    }

    private static bool SetString(uint format, string text)
    {
        var bytes = new byte[(text.Length + 1) * sizeof(char)]; // NUL-terminated UTF-16
        MemoryMarshal.AsBytes(text.AsSpan()).CopyTo(bytes);
        return SetBytes(format, bytes);
    }

    private static unsafe bool SetBytes(uint format, ReadOnlySpan<byte> data)
    {
        var handle = PInvoke.GlobalAlloc(GLOBAL_ALLOC_FLAGS.GMEM_MOVEABLE, (nuint)Math.Max(data.Length, 1));
        if (handle.IsNull)
        {
            return false;
        }
        var target = PInvoke.GlobalLock(handle);
        if (target is null)
        {
            PInvoke.GlobalFree(handle);
            return false;
        }
        data.CopyTo(new Span<byte>(target, data.Length));
        PInvoke.GlobalUnlock(handle);
        // On success the clipboard owns the memory; on failure it is still ours.
        if (PInvoke.SetClipboardData(format, (HANDLE)(nint)handle.Value).IsNull)
        {
            PInvoke.GlobalFree(handle);
            return false;
        }
        return true;
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Warning, Message = "The clipboard refused some or all of the original formats during rollback")]
        public static partial void RollbackFailed(ILogger logger);

        [LoggerMessage(Level = LogLevel.Warning, Message = "An abandoned clipboard operation failed")]
        public static partial void LateFailure(ILogger logger, Exception exception);


        [LoggerMessage(Level = LogLevel.Warning, Message = "The app holding the clipboard did not answer within {Seconds} s; carrying on without it")]
        public static partial void OwnerNotAnswering(ILogger logger, double seconds);
    }
}
