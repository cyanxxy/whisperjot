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
using WhisperJot.Core.Session;

namespace WhisperJot.Core.Insertion;

/// <summary>
/// The Windows insertion ladder: the text goes where the cursor is now, typed
/// or pasted. The clipboard is only for what Windows makes impossible: no
/// window can take keys (the lock screen), or the window runs as administrator
/// and silently drops input from a normal app.
/// </summary>
/// <remarks>
/// <para>
/// Unlike macOS, the target is the app in front when the words are ready, not
/// the one in front at key-down: switching apps while it transcribes sends the
/// words to the app you switched to, never to "Copied, press Ctrl+V" (the
/// user's choice for the Windows app).
/// </para>
/// <para>
/// Windows has no accessibility API that inserts at the caret (UI Automation's
/// ValuePattern replaces the whole value), so text is typed or pasted. Short
/// single-line text is typed as Unicode, which leaves the clipboard alone;
/// anything longer or with a line break is pasted, and typed (line breaks as
/// Shift+Enter) only when the paste cannot run.
/// </para>
/// </remarks>
public sealed partial class InsertionCoordinator : ITextInserter
{
    /// <summary>Longer than this, typing is slower than a paste and more likely to be reordered.</summary>
    public const int MaxTypedLength = 200;

    /// <summary>How long an open menu may keep the keys before the text gives up and waits on the clipboard.</summary>
    public static readonly TimeSpan MenuWait = TimeSpan.FromSeconds(1.5);

    private static readonly TimeSpan MenuPoll = TimeSpan.FromMilliseconds(100);

    /// <summary>How long a held modifier may keep the text waiting before it goes to the clipboard.</summary>
    public static readonly TimeSpan ModifierWait = TimeSpan.FromSeconds(2);

    private static readonly TimeSpan ModifierPoll = TimeSpan.FromMilliseconds(25);

    /// <summary>The app in front can change while focus is checked; stop after this many changes.</summary>
    private const int MaxRetargets = 3;

    private readonly ClipboardPaster _paster;
    private readonly IKeyboardOutput _keyboard;
    private readonly IFocusInspector _focus;
    private readonly IForegroundWindow _foreground;
    private readonly IKeyboardState _keyboardState;
    private readonly TimeProvider _time;
    private readonly ILogger _log;

    /// <summary>Creates the ladder.</summary>
    public InsertionCoordinator(
        ClipboardPaster paster,
        IKeyboardOutput keyboard,
        IFocusInspector focus,
        IForegroundWindow foreground,
        IKeyboardState keyboardState,
        ILogger? logger = null,
        TimeProvider? time = null)
    {
        _paster = paster;
        _keyboard = keyboard;
        _focus = focus;
        _foreground = foreground;
        _keyboardState = keyboardState;
        _log = logger ?? NullLogger.Instance;
        _time = time ?? TimeProvider.System;
    }

    /// <inheritdoc/>
    /// <remarks>
    /// History keeps the words if neither insertion nor copying succeeds.
    /// </remarks>
    public async Task<InsertionOutcome> InsertAsync(string text, DictationContext context, CancellationToken cancellationToken)
    {
        var initialRevision = _paster.SequenceNumber;
        try
        {
            return await RunLadderAsync(text, context, cancellationToken);
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            Log.LadderFailed(_log, e);
            return await CopyAsync(text, initialRevision, cancellationToken);
        }
    }

    private async Task<InsertionOutcome> RunLadderAsync(string text, DictationContext startedIn, CancellationToken cancellationToken)
    {
        if (startedIn.CopyOnly)
        {
            Log.CopyOnly(_log);
            return await CopyAsync(text, expected: null, cancellationToken);
        }
        // First, before the target is chosen: a held Alt is often an Alt+Tab
        // in progress, and the app in front once it is let go is the target.
        if (!await ModifiersReleasedAsync(cancellationToken))
        {
            // Still held: whatever went out would combine with it, and be
            // reported as inserted. The clipboard is honest.
            Log.ModifierHeld(_log);
            return await CopyAsync(text, expected: null, cancellationToken);
        }
        var target = _foreground.Current;
        long window;
        long? focusedWindow;
        for (var retarget = 0; ; retarget++)
        {
            if (target.TargetProcessId is null)
            {
                // The lock screen or the secure desktop: nothing can take keys.
                Log.NoWindow(_log);
                return await CopyAsync(text, expected: null, cancellationToken);
            }
            if (target.TargetProcessId != startedIn.TargetProcessId)
            {
                Log.InsertingIntoAppInFront(_log);
            }
            window = _foreground.WindowId;
            focusedWindow = _keyboard.FocusedWindowId;
            var inspected = await InspectAsync(target, cancellationToken);
            // A focus result already queued at lock can still name the same
            // window after unlock. SendInput orders only one call at a time
            // (Microsoft Learn, SendInput, checked 2026-12-30).
            cancellationToken.ThrowIfCancellationRequested();
            switch (inspected)
            {
                case FocusVerdict.SecureField:
                    Log.SecureField(_log);
                    return InsertionOutcome.BlockedSecureField; // History only, never the clipboard
                case FocusVerdict.Elsewhere or FocusVerdict.Unknown:
                    Log.FocusUnavailable(_log);
                    return await CopyAsync(text, expected: null, cancellationToken);
            }
            // Checking focus takes time; an Alt+Tab meanwhile moves the target, not the words to the clipboard.
            var now = _foreground.Current;
            if (window != 0 && window == _foreground.WindowId && now.TargetProcessId == target.TargetProcessId
                && focusedWindow == _keyboard.FocusedWindowId)
            {
                break;
            }
            if (retarget == MaxRetargets)
            {
                return InsertionOutcome.FrontmostChanged;
            }
            target = now;
        }

        if (!_foreground.AcceptsSyntheticInput)
        {
            // An elevated window drops our input without an error.
            Log.InputBlocked(_log);
            return await CopyAsync(text, expected: null, cancellationToken);
        }
        if (_foreground.IsShellSurface)
        {
            // The desktop or a taskbar: it would swallow the words and look inserted.
            Log.ShellSurface(_log);
            return await CopyAsync(text, expected: null, cancellationToken);
        }
        bool StillTarget() => _foreground.ProcessId == target.TargetProcessId && _foreground.WindowId == window
            && _keyboard.FocusedWindowId == focusedWindow && !_keyboardState.ModifierHeld;

        // A browser can move focus to a password field without changing HWND.
        // Recheck UI Automation after the clipboard wait and between batches.
        var verdict = FocusVerdict.InTarget;
        async Task<FocusVerdict> RecheckAsync()
        {
            if (!StillTarget())
            {
                return FocusVerdict.Elsewhere;
            }
            var result = await _focus.InspectAsync(target, cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            return result == FocusVerdict.InTarget && !StillTarget() ? FocusVerdict.Elsewhere : result;
        }

        var firstBatch = true;
        async ValueTask<bool> BeforeBatchAsync()
        {
            if (firstBatch)
            {
                firstBatch = false;
                return StillTarget();
            }
            verdict = await RecheckAsync();
            return verdict == FocusVerdict.InTarget;
        }

        InsertionOutcome? Interrupted() => verdict switch
        {
            FocusVerdict.SecureField => InsertionOutcome.BlockedSecureField,
            FocusVerdict.InTarget when StillTarget() => null,
            _ => InsertionOutcome.FrontmostChanged,
        };

        if (ShouldType(text, target))
        {
            var beforeTyping = _paster.SequenceNumber;
            var typed = await _keyboard.TypeTextAsync(text, BeforeBatchAsync, cancellationToken);
            if (typed == text.Length)
            {
                Log.Typed(_log);
                return InsertionOutcome.Inserted;
            }
            if (Interrupted() is { } stopped)
            {
                return stopped;
            }
            if (typed > 0)
            {
                // Part of the text is in the app already (the window stopped
                // taking input partway), so a paste would insert the whole thing
                // a second time. Type what is missing instead.
                var rest = text[typed..];
                if (await _keyboard.TypeTextAsync(rest, BeforeBatchAsync, cancellationToken) == rest.Length)
                {
                    Log.TypedTheRest(_log, typed, text.Length);
                    return InsertionOutcome.Inserted;
                }
                // Still refused. The words go to the clipboard whole, as
                // everywhere else in the ladder; a chip offering only the tail
                // would need a terminal state of its own, and those are pinned
                // across both apps by the shared state machine.
                Log.TypingStoppedPartway(_log, typed, text.Length);
                return Interrupted() ?? await CopyAsync(text, beforeTyping, cancellationToken);
            }
            Log.TypingRefused(_log);
        }
        var (paste, revision) = await _paster.TryPasteAsync(text, AppQuirks.PasteChordFor(target.TargetProcessName),
            RecheckAsync, cancellationToken);
        switch (paste)
        {
            case PasteResult.SecureField:
                Log.SecureField(_log);
                return InsertionOutcome.BlockedSecureField;
            case PasteResult.Interrupted:
                return InsertionOutcome.FrontmostChanged;
            case PasteResult.Posted:
                Log.Pasted(_log);
                return InsertionOutcome.Inserted;
        }
        // The clipboard wait or a failed press may have outlasted the focus
        // check. A fallback must also respect a copy made while typing.
        verdict = await RecheckAsync();
        if (Interrupted() is { } interrupted)
        {
            return interrupted;
        }
        if (!AppQuirks.MustPaste(target.TargetProcessName))
        {
            firstBatch = true;
            if (await _keyboard.TypeTextAsync(text, BeforeBatchAsync, cancellationToken) == text.Length)
            {
                Log.TypedAfterPasteFailed(_log);
                return InsertionOutcome.Inserted;
            }
            Log.PasteFailed(_log);
        }
        return Interrupted() ?? await CopyAsync(text, revision, cancellationToken);
    }

    /// <summary>
    /// The focus verdict, giving an open menu a moment to close: typed keys
    /// would drive the menu, so the words wait for it rather than go to the clipboard.
    /// </summary>
    private async Task<FocusVerdict> InspectAsync(DictationContext target, CancellationToken cancellationToken)
    {
        var verdict = await _focus.InspectAsync(target, cancellationToken);
        var waited = TimeSpan.Zero;
        while (verdict == FocusVerdict.Elsewhere && waited < MenuWait)
        {
            await Task.Delay(MenuPoll, _time, cancellationToken);
            waited += MenuPoll;
            verdict = await _focus.InspectAsync(target, cancellationToken);
        }
        return verdict;
    }

    /// <summary>
    /// Waits, bounded, for the user to let go of Ctrl, Alt, Shift and Win: a
    /// dictation key released a beat late, or a shortcut begun as the words
    /// arrived, would otherwise combine with every key sent.
    /// </summary>
    private async Task<bool> ModifiersReleasedAsync(CancellationToken cancellationToken)
    {
        var waited = TimeSpan.Zero;
        while (_keyboardState.ModifierHeld)
        {
            if (waited >= ModifierWait)
            {
                return false;
            }
            await Task.Delay(ModifierPoll, _time, cancellationToken);
            waited += ModifierPoll;
        }
        return true;
    }

    private async Task<InsertionOutcome> CopyAsync(string text, uint? expected, CancellationToken cancellationToken)
    {
        try
        {
            return await _paster.CopyIfCurrentAsync(text, expected, cancellationToken)
                ? InsertionOutcome.FellBackToClipboard : InsertionOutcome.FrontmostChanged;
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            Log.CopyFailed(_log, e);
            return InsertionOutcome.FrontmostChanged;
        }
    }

    private static bool ShouldType(string text, DictationContext target) =>
        text.Length <= MaxTypedLength
        && !text.Contains('\n', StringComparison.Ordinal)
        && !text.Contains('\r', StringComparison.Ordinal)
        && !AppQuirks.MustPaste(target.TargetProcessName);

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Information, Message = "The app in front changed since the dictation began: inserting into the one in front now")]
        public static partial void InsertingIntoAppInFront(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "The desktop or a taskbar is in front, which takes no text: clipboard")]
        public static partial void ShellSurface(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "No window can take keys (the lock screen or a secure desktop): clipboard")]
        public static partial void NoWindow(ILogger logger);

        [LoggerMessage(Level = LogLevel.Warning, Message = "A password field has focus: refusing (text in History only)")]
        public static partial void SecureField(ILogger logger);

        [LoggerMessage(Level = LogLevel.Error, Message = "The insertion ladder failed, trying the clipboard")]
        public static partial void LadderFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Clipboard copy failed, leaving the transcript in History")]
        public static partial void CopyFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Warning, Message = "The window in front runs as administrator and drops input from this app: clipboard only")]
        public static partial void InputBlocked(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Keyboard focus stayed outside the window in front (a menu that did not close): clipboard")]
        public static partial void FocusUnavailable(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "The PC locked or slept during this dictation: clipboard, never typed into whatever is in front now")]
        public static partial void CopyOnly(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "A modifier key stayed held; the text goes to the clipboard rather than combine with it")]
        public static partial void ModifierHeld(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Inserted by typing")]
        public static partial void Typed(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Typing was refused; pasting instead")]
        public static partial void TypingRefused(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information,
            Message = "Typing stopped after {Typed} of {Total} characters; the rest went in on a second attempt")]
        public static partial void TypedTheRest(ILogger logger, int typed, int total);

        [LoggerMessage(Level = LogLevel.Warning,
            Message = "Typing stopped after {Typed} of {Total} characters and would not resume; the whole text goes to the clipboard rather than in twice")]
        public static partial void TypingStoppedPartway(ILogger logger, int typed, int total);

        [LoggerMessage(Level = LogLevel.Information, Message = "Inserted by pasting")]
        public static partial void Pasted(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "The clipboard was busy; inserted by typing instead")]
        public static partial void TypedAfterPasteFailed(ILogger logger);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Neither paste nor typing could run: clipboard")]
        public static partial void PasteFailed(ILogger logger);
    }
}
