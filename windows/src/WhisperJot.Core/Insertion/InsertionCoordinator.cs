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
/// The Windows insertion ladder: guards, then typing or a guarded paste, then
/// the clipboard with a visible hint. Never blind: whenever focus is not provably
/// where the user started, the text goes to the clipboard instead.
/// </summary>
/// <remarks>
/// Windows has no accessibility API that inserts at the caret (UI Automation's
/// ValuePattern replaces the whole value), so UI Automation is used to check
/// focus, not to write. Short single-line text is typed as Unicode, which leaves
/// the clipboard alone; anything with a line break is pasted, because a typed
/// newline is an Enter key and sends the message in every chat app.
/// </remarks>
public sealed partial class InsertionCoordinator : ITextInserter
{
    /// <summary>Longer than this, typing is slower than a paste and more likely to be reordered.</summary>
    public const int MaxTypedLength = 200;

    private readonly ClipboardPaster _paster;
    private readonly IKeyboardOutput _keyboard;
    private readonly IFocusInspector _focus;
    private readonly IForegroundWindow _foreground;
    private readonly ILogger _log;

    /// <summary>Creates the ladder.</summary>
    public InsertionCoordinator(
        ClipboardPaster paster,
        IKeyboardOutput keyboard,
        IFocusInspector focus,
        IForegroundWindow foreground,
        ILogger? logger = null)
    {
        _paster = paster;
        _keyboard = keyboard;
        _focus = focus;
        _foreground = foreground;
        _log = logger ?? NullLogger.Instance;
    }

    /// <inheritdoc/>
    /// <remarks>
    /// Never throws: any failure ends with the text on the clipboard, so "copied"
    /// is always true. That fallback copy is never cancelled: it is where the
    /// words go when nothing else worked.
    /// </remarks>
    public async Task<InsertionOutcome> InsertAsync(string text, DictationContext context, CancellationToken cancellationToken)
    {
        try
        {
            return await RunLadderAsync(text, context, cancellationToken);
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            Log.LadderFailed(_log, e);
            await _paster.CopyOnlyAsync(text, CancellationToken.None);
            return InsertionOutcome.FellBackToClipboard;
        }
    }

    private async Task<InsertionOutcome> RunLadderAsync(string text, DictationContext context, CancellationToken cancellationToken)
    {
        // Guard 1: is the user still where they started dictating?
        if (ForegroundMoved(context))
        {
            Log.ForegroundChanged(_log);
            await _paster.CopyOnlyAsync(text, CancellationToken.None);
            return InsertionOutcome.FrontmostChanged;
        }

        switch (await _focus.InspectAsync(context, cancellationToken))
        {
            case FocusVerdict.SecureField:
                Log.SecureField(_log);
                return InsertionOutcome.BlockedSecureField; // History only, never the clipboard
            case FocusVerdict.Elsewhere:
                // Proven focus theft: same treatment as a changed foreground.
                Log.FocusElsewhere(_log);
                await _paster.CopyOnlyAsync(text, CancellationToken.None);
                return InsertionOutcome.FrontmostChanged;
            case FocusVerdict.Unknown when !AppQuirks.IsTerminal(context.TargetProcessName):
                // We can't say where keys would go; the chip lets the user finish it.
                Log.FocusUnknown(_log);
                await _paster.CopyOnlyAsync(text, CancellationToken.None);
                return InsertionOutcome.FellBackToClipboard;
        }

        // Guard 1 again: inspecting focus takes time, and an Alt+Tab in that
        // window would land the keys in the wrong app.
        if (ForegroundMoved(context))
        {
            Log.ForegroundChanged(_log);
            await _paster.CopyOnlyAsync(text, CancellationToken.None);
            return InsertionOutcome.FrontmostChanged;
        }
        if (!_foreground.AcceptsSyntheticInput)
        {
            // An elevated window drops our input without an error.
            Log.InputBlocked(_log);
            await _paster.CopyOnlyAsync(text, CancellationToken.None);
            return InsertionOutcome.FellBackToClipboard;
        }

        if (ShouldType(text, context))
        {
            if (await _keyboard.TypeTextAsync(text, cancellationToken))
            {
                Log.Typed(_log);
                return InsertionOutcome.Inserted;
            }
            Log.TypingRefused(_log);
        }
        if (await _paster.PasteAsync(text, cancellationToken))
        {
            Log.Pasted(_log);
            return InsertionOutcome.Inserted;
        }
        Log.PasteFailed(_log);
        await _paster.CopyOnlyAsync(text, CancellationToken.None);
        return InsertionOutcome.FellBackToClipboard;
    }

    private bool ForegroundMoved(DictationContext context) =>
        context.TargetProcessId is int expected && _foreground.ProcessId is int now && now != expected;

    private static bool ShouldType(string text, DictationContext context) =>
        text.Length <= MaxTypedLength
        && !text.Contains('\n', StringComparison.Ordinal)
        && !text.Contains('\r', StringComparison.Ordinal)
        && !AppQuirks.MustPaste(context.TargetProcessName);

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Information, Message = "Foreground changed since the session began: no blind insert")]
        public static partial void ForegroundChanged(ILogger logger);

        [LoggerMessage(Level = LogLevel.Warning, Message = "A password field has focus: refusing (text in History only)")]
        public static partial void SecureField(ILogger logger);

        [LoggerMessage(Level = LogLevel.Error, Message = "The insertion ladder failed; the text is on the clipboard")]
        public static partial void LadderFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Warning, Message = "The foreground window does not accept synthetic input: clipboard only")]
        public static partial void InputBlocked(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Keyboard focus is outside the dictation's window (another app, or an open menu): clipboard")]
        public static partial void FocusElsewhere(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Nothing could say where keys would go: clipboard")]
        public static partial void FocusUnknown(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Inserted by typing")]
        public static partial void Typed(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Typing was refused; pasting instead")]
        public static partial void TypingRefused(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "Inserted by pasting")]
        public static partial void Pasted(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "The paste could not run (clipboard busy, or keys refused): clipboard")]
        public static partial void PasteFailed(ILogger logger);
    }
}
