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

    private readonly Thread _ownerThread;
    private readonly ConcurrentQueue<Action> _work = new();
    private readonly ILogger _log;
    private HWND _owner;
    private uint _ownerThreadId;

    /// <summary>Starts the owner window's thread and waits until the window exists.</summary>
    public Win32Clipboard(ILogger? logger = null)
    {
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
    public Task<ClipboardContents?> ReadAsync(CancellationToken cancellationToken = default) =>
        WithClipboardAsync<ClipboardContents?>(ReadOpen, whenLocked: null, cancellationToken);

    /// <inheritdoc/>
    public Task<ClipboardWrite?> WriteIfCurrentAsync(string text, string marker, uint expected,
        ClipboardContents snapshot, CancellationToken cancellationToken) =>
        // OpenClipboard excludes competing writers. Capture the revision before
        // CloseClipboard lets a listener open it (Win32 clipboard docs, 2026-12-27).
        WithClipboardAsync<ClipboardWrite?>(() =>
        {
            if (SequenceNumber != expected)
            {
                return null;
            }
            var written = WriteTextOpen(text, marker, snapshot);
            return new ClipboardWrite(written, SequenceNumber);
        }, whenLocked: null, cancellationToken);

    /// <inheritdoc/>
    public Task<bool> WriteTextAsync(string text, string? sessionMarker, CancellationToken cancellationToken = default) =>
        WithClipboardAsync(() => WriteTextOpen(text, sessionMarker), whenLocked: false, cancellationToken);

    /// <inheritdoc/>
    public Task<bool> RestoreAsync(ClipboardContents contents, uint sequence, string marker, CancellationToken cancellationToken = default) =>
        // OpenClipboard excludes other writers (Microsoft Learn, 2026-12-25).
        // Recheck inside the successful open, after any retries.
        WithClipboardAsync(() => SequenceNumber == sequence && ReadString(s_markerFormat) == marker
            && RestoreOpen(contents), whenLocked: false, cancellationToken);

    private unsafe ClipboardContents ReadOpen()
    {
        var formats = new List<ClipboardFormatData>();
        string? marker = null;
        for (var format = PInvoke.EnumClipboardFormats(0); format != 0; format = PInvoke.EnumClipboardFormats(format))
        {
            if (format == s_markerFormat)
            {
                marker = ReadString(format);
            }
            else if (IsMemoryFormat(format) && ReadBytes(format) is { } data)
            {
                formats.Add(new ClipboardFormatData(format, data));
            }
        }
        // Delayed formats can render during the read. Bind the snapshot to
        // the resulting revision (GetClipboardSequenceNumber, 2026-12-27).
        return new ClipboardContents(formats, marker, SequenceNumber);
    }

    private static bool WriteTextOpen(string text, string? sessionMarker, ClipboardContents? rollback = null)
    {
        if (!PInvoke.EmptyClipboard())
        {
            return false;
        }
        // Transcripts must not be archived by clipboard history, synced to
        // other devices, or captured by clipboard managers.
        var excluded = SetBytes(s_excludeFromMonitors, [0]);
        var privateHistory = SetBytes(s_allowHistory, BitConverter.GetBytes(0));
        var local = SetBytes(s_allowCloud, BitConverter.GetBytes(0));
        var marked = sessionMarker is null || SetString(s_markerFormat, sessionMarker);
        if (excluded && privateHistory && local && marked && SetString((uint)CLIPBOARD_FORMAT.CF_UNICODETEXT, text))
        {
            return true;
        }
        if (rollback is not null)
        {
            RestoreOpen(rollback);
        }
        return false;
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
    private async Task<T> WithClipboardAsync<T>(Func<T> body, T whenLocked, CancellationToken cancellationToken)
    {
        for (var attempt = 0; attempt < OpenAttempts; attempt++)
        {
            var outcome = await OnOwnerThreadAsync(() =>
            {
                if (!PInvoke.OpenClipboard(_owner))
                {
                    return (Opened: false, Value: whenLocked);
                }
                try
                {
                    return (Opened: true, Value: body());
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
            await Task.Delay(OpenRetryGap, cancellationToken);
        }
        return whenLocked;
    }

    /// <summary>
    /// Runs <paramref name="work"/> on the owner thread; null when it did not
    /// finish within <see cref="OperationDeadline"/>. Work not yet started by
    /// then never runs. Work already inside a call that is waiting on another
    /// app finishes when that app answers, and its result is dropped; the
    /// callers treat null as a locked clipboard, which they already survive.
    /// </summary>
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "Nothing is swallowed: the failure goes to the caller, as when the call ran on its thread; escaping on the owner thread would end the process.")]
    private async Task<TResult?> OnOwnerThreadAsync<TResult>(Func<TResult> work, CancellationToken cancellationToken)
        where TResult : struct
    {
        var done = new TaskCompletionSource<TResult>(TaskCreationOptions.RunContinuationsAsynchronously);
        var abandoned = 0;
        _work.Enqueue(() =>
        {
            if (Volatile.Read(ref abandoned) == 1)
            {
                return;
            }
            try
            {
                done.TrySetResult(work());
            }
            catch (Exception e)
            {
                done.TrySetException(e);
            }
        });
        PInvoke.PostThreadMessage(_ownerThreadId, RunMessage, default, default);
        try
        {
            return await done.Task.WaitAsync(OperationDeadline, cancellationToken).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            Interlocked.Exchange(ref abandoned, 1);
            Log.OwnerNotAnswering(_log, OperationDeadline.TotalSeconds);
            return null;
        }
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

    private static string? ReadString(uint format) =>
        ReadBytes(format) is { } bytes ? MemoryMarshal.Cast<byte, char>(bytes).ToString().TrimEnd('\0') : null;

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
        [LoggerMessage(Level = LogLevel.Warning, Message = "The app holding the clipboard did not answer within {Seconds} s; carrying on without it")]
        public static partial void OwnerNotAnswering(ILogger logger, double seconds);
    }
}
