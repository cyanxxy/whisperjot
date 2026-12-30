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

using System.Text;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Session;
using WhisperJot.Core.Tests.Transcription;

namespace WhisperJot.Core.Tests.Insertion;

internal sealed class FakeClipboard : IClipboard
{
    private ClipboardContents _contents;

    public FakeClipboard(string? userText = "user's clipboard") =>
        _contents = userText is null ? ClipboardContents.Empty : Text(userText);

    public uint SequenceNumber { get; private set; } = 1;

    public bool Locked { get; set; }

    public int Restores { get; private set; }

    public string? CurrentText => _contents.Formats.Count == 0 ? null : Encoding.UTF8.GetString(_contents.Formats[0].Data.Span);

    /// <summary>A clipboard another app has wedged: the read throws instead of answering.</summary>
    public Exception? ReadThrows { get; set; }

    public Task<ClipboardContents?> ReadIfCurrentAsync(uint expected, CancellationToken cancellationToken) =>
        ReadThrows is { } error ? Task.FromException<ClipboardContents?>(error)
            : Task.FromResult(Locked || expected != SequenceNumber ? null : _contents with { Sequence = SequenceNumber });

    /// <summary>Writes are refused while reads still answer (another app opened the clipboard between the two).</summary>
    public bool WritesRefused { get; set; }

    private Task<bool> WriteTextAsync(string text, string? sessionMarker, CancellationToken cancellationToken = default)
    {
        if (Locked || WritesRefused)
        {
            return Task.FromResult(false);
        }
        _contents = Text(text) with { SessionMarker = sessionMarker };
        SequenceNumber++;
        return Task.FromResult(true);
    }

    public async Task<ClipboardWrite?> WriteIfCurrentAsync(string text, string? marker, uint expected,
        ClipboardContents snapshot, CancellationToken cancellationToken)
    {
        if (SequenceNumber != expected || Locked)
        {
            return null;
        }
        var written = await WriteTextAsync(text, marker, cancellationToken);
        return new ClipboardWrite(written, SequenceNumber);
    }

    public Task<bool> RestoreAsync(ClipboardContents contents, uint sequence, string marker, CancellationToken cancellationToken = default)
    {
        if (ReadThrows is { } error)
        {
            return Task.FromException<bool>(error);
        }
        if (Locked || sequence != SequenceNumber || marker != _contents.SessionMarker)
        {
            return Task.FromResult(false);
        }
        _contents = contents;
        SequenceNumber++;
        Restores++;
        return Task.FromResult(true);
    }

    /// <summary>The user copying something themselves.</summary>
    public void UserCopies(string text)
    {
        _contents = Text(text);
        SequenceNumber++;
    }

    public void Replace(ClipboardContents contents)
    {
        _contents = contents;
        SequenceNumber++;
    }

    private static ClipboardContents Text(string text) => new([new ClipboardFormatData(13, Encoding.UTF8.GetBytes(text))]);
}

internal sealed class FakeKeyboard : IKeyboardOutput
{
    public long? FocusedWindowId { get; set; }
    public Action? OnType { get; set; }
    public Action? OnPress { get; set; }

    public bool TypingWorks { get; set; } = true;

    public bool PasteWorks { get; set; } = true;

    /// <summary>Characters the window accepts, one entry per call; past the end it takes everything.</summary>
    public Queue<int> StopsAfter { get; } = new();

    /// <summary>Everything typed so far, across calls, as the app would see it.</summary>
    public string? Typed { get; private set; }

    public int Pastes { get; private set; }

    public async Task<int> TypeTextAsync(string text, Func<ValueTask<bool>> stillTarget, CancellationToken cancellationToken)
    {
        if (!await stillTarget())
        {
            return 0;
        }
        OnType?.Invoke();
        if (!TypingWorks)
        {
            return 0;
        }
        var delivered = StopsAfter.TryDequeue(out var limit) ? Math.Min(limit, text.Length) : text.Length;
        Typed += text[..delivered];
        return delivered;
    }

    public PasteChord? LastChord { get; private set; }

    public Task<bool> PressPasteAsync(PasteChord chord, CancellationToken cancellationToken)
    {
        OnPress?.Invoke();
        if (PasteWorks)
        {
            Pastes++;
            LastChord = chord;
        }
        return Task.FromResult(PasteWorks);
    }
}

internal sealed class FakeKeyboardState : IKeyboardState
{
    /// <summary>How many more reads report a modifier held.</summary>
    public int HeldForReads { get; set; }

    /// <summary>Runs on the first read that reports the modifiers let go.</summary>
    public Action? OnRelease { get; set; }

    public bool ModifierHeld
    {
        get
        {
            if (HeldForReads-- > 0)
            {
                return true;
            }
            OnRelease?.Invoke();
            OnRelease = null;
            return false;
        }
    }
}

internal sealed class FakeFocus(FocusVerdict verdict) : IFocusInspector
{
    public FocusVerdict Verdict { get; set; } = verdict;

    /// <summary>Verdicts to give first, one per inspection, before <see cref="Verdict"/>.</summary>
    public Queue<FocusVerdict> Sequence { get; } = new();

    public Action? DuringInspection { get; set; }

    public Exception? Failure { get; set; }

    public List<DictationContext> Inspected { get; } = [];

    public Task<FocusVerdict> InspectAsync(DictationContext context, CancellationToken cancellationToken)
    {
        Inspected.Add(context);
        DuringInspection?.Invoke();
        if (Failure is not null)
        {
            return Task.FromException<FocusVerdict>(Failure);
        }
        return Task.FromResult(Sequence.TryDequeue(out var next) ? next : Verdict);
    }
}

internal sealed class FakeForeground : IForegroundWindow
{
    public int? ProcessId { get; set; } = 42;

    public long WindowId { get; set; } = 1;

    public string ProcessName { get; set; } = "notepad";

    public DictationContext Current =>
        ProcessId is int pid ? new DictationContext(ProcessName, ProcessName, pid) : DictationContext.Empty;

    public bool AcceptsSyntheticInput { get; set; } = true;

    public bool IsShellSurface { get; set; }
}

public sealed class InsertionCoordinatorTests : IDisposable
{
    private static readonly DictationContext Target = new("notepad", "Notepad", 42);

    private readonly FakeClipboard _clipboard = new();
    private readonly FakeKeyboard _keyboard = new();
    private readonly FakeFocus _focus = new(FocusVerdict.InTarget);
    private readonly FakeForeground _foreground = new();
    private readonly FakeKeyboardState _keys = new();
    private readonly FakeTimeProvider _time = new();
    private readonly ClipboardPaster _paster;
    private readonly InsertionCoordinator _ladder;

    public InsertionCoordinatorTests()
    {
        _paster = new ClipboardPaster(_clipboard, _keyboard, _time);
        _ladder = new InsertionCoordinator(_paster, _keyboard, _focus, _foreground, _keys, time: _time);
    }

    public void Dispose() => _paster.Dispose();

    [Fact]
    public async Task Repeated_window_changes_within_one_process_stop_delivery()
    {
        _focus.DuringInspection = () => _foreground.WindowId++;
        Assert.Equal(InsertionOutcome.FrontmostChanged, await Insert("words"));
        Assert.Null(_keyboard.Typed);
        Assert.Equal(0, _keyboard.Pastes);
        Assert.Equal(1u, _clipboard.SequenceNumber);
    }

    private Task<InsertionOutcome> Insert(string text, DictationContext? context = null) =>
        _ladder.InsertAsync(text, context ?? Target, CancellationToken.None);

    [Fact]
    public async Task Short_single_line_text_is_typed_and_the_clipboard_is_untouched()
    {
        Assert.Equal(InsertionOutcome.Inserted, await Insert("Let's meet at 3."));
        Assert.Equal("Let's meet at 3.", _keyboard.Typed);
        Assert.Equal(0, _keyboard.Pastes);
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task Multi_line_text_is_pasted_because_a_typed_newline_would_send_the_message()
    {
        Assert.Equal(InsertionOutcome.Inserted, await Insert("Line one.\nLine two."));
        Assert.Null(_keyboard.Typed);
        Assert.Equal(1, _keyboard.Pastes);
    }

    [Fact]
    public async Task Long_text_is_pasted()
    {
        Assert.Equal(InsertionOutcome.Inserted, await Insert(new string('a', InsertionCoordinator.MaxTypedLength + 1)));
        Assert.Equal(1, _keyboard.Pastes);
    }

    [Fact]
    public async Task The_text_waits_for_a_held_modifier_to_be_let_go()
    {
        _keys.HeldForReads = 10; // a quarter of a second
        Assert.Equal(InsertionOutcome.Inserted, await Clock.DriveAsync(Insert("hello"), _time));
        Assert.Equal("hello", _keyboard.Typed);
    }

    [Fact]
    public async Task A_dictation_the_lock_ended_goes_to_the_clipboard_whatever_is_in_front()
    {
        var locked = Target with { CopyOnly = true };
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("hello", locked));
        Assert.Null(_keyboard.Typed);
        Assert.Equal("hello", _clipboard.CurrentText);
    }

    [Fact]
    public async Task An_alt_tab_during_the_wait_sends_the_text_to_the_app_switched_to()
    {
        _keys.HeldForReads = 10;
        _keys.OnRelease = () =>
        {
            _foreground.ProcessId = 99;
            _foreground.ProcessName = "windowsterminal";
        };

        await Clock.DriveAsync(Insert("echo hi\nls", new DictationContext("winword", "Word", 42)), _time);

        // Chosen after the wait: the terminal's own paste key, not Word's.
        Assert.Equal(PasteChord.CtrlShiftV, _keyboard.LastChord);
        Assert.Contains(_focus.Inspected, context => context.TargetProcessId == 99);
    }

    [Fact]
    public async Task A_modifier_held_too_long_sends_the_text_to_the_clipboard_not_into_a_shortcut()
    {
        _keys.HeldForReads = int.MaxValue;
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Clock.DriveAsync(Insert("hello"), _time));
        Assert.Null(_keyboard.Typed);
        Assert.Equal(0, _keyboard.Pastes);
        Assert.Equal("hello", _clipboard.CurrentText);
    }

    [Fact]
    public async Task Terminals_are_pasted()
    {
        _foreground.ProcessName = "windowsterminal";
        var terminal = new DictationContext("windowsterminal", "Terminal", 42);
        Assert.Equal(InsertionOutcome.Inserted, await Insert("git status", terminal));
        Assert.Null(_keyboard.Typed);
        Assert.Equal(1, _keyboard.Pastes);
        Assert.Equal(PasteChord.CtrlShiftV, _keyboard.LastChord); // Ctrl+V is the shell's there
    }

    [Theory]
    [InlineData("putty", PasteChord.ShiftInsert)]
    [InlineData("mintty", PasteChord.ShiftInsert)]
    [InlineData("alacritty", PasteChord.CtrlShiftV)]
    [InlineData("conhost", PasteChord.CtrlV)]
    [InlineData("powershell", PasteChord.CtrlV)]
    [InlineData("winword", PasteChord.CtrlV)]
    public async Task Each_app_gets_the_keystroke_that_pastes_there(string process, PasteChord chord)
    {
        _foreground.ProcessName = process;
        await Insert(new string('a', InsertionCoordinator.MaxTypedLength + 1), new DictationContext(process, process, 42));
        Assert.Equal(chord, _keyboard.LastChord);
    }

    [Fact]
    public async Task A_classic_console_is_pasted_into_not_typed()
    {
        // A typed line break there is an Enter that runs a half-dictated command.
        _foreground.ProcessName = "cmd";
        await Insert("dir", new DictationContext("cmd", "Command Prompt", 42));
        Assert.Null(_keyboard.Typed);
        Assert.Equal(1, _keyboard.Pastes);
    }

    [Fact]
    public async Task Switching_apps_before_the_words_arrive_inserts_into_the_app_in_front_now()
    {
        _foreground.ProcessId = 99;
        _foreground.ProcessName = "winword";
        Assert.Equal(InsertionOutcome.Inserted, await Insert("hello"));
        Assert.Equal("hello", _keyboard.Typed);
        Assert.Equal(99, _focus.Inspected.Single().TargetProcessId); // focus was checked in the new app
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task A_switch_during_focus_inspection_follows_the_user()
    {
        _focus.DuringInspection = () =>
        {
            _foreground.ProcessId = 99; // Alt+Tab mid-flight
            _focus.DuringInspection = null;
        };
        Assert.Equal(InsertionOutcome.Inserted, await Insert("hello"));
        Assert.Equal([42, 99], _focus.Inspected.Select(c => c.TargetProcessId));
        Assert.Equal("hello", _keyboard.Typed);
    }

    [Fact]
    public async Task An_open_menu_gets_a_moment_to_close_then_the_text_goes_in()
    {
        _focus.Sequence.Enqueue(FocusVerdict.Elsewhere);
        _focus.Sequence.Enqueue(FocusVerdict.Elsewhere);
        Assert.Equal(InsertionOutcome.Inserted, await Clock.DriveAsync(Insert("hello"), _time));
        Assert.Equal("hello", _keyboard.Typed);
    }

    [Fact]
    public async Task A_menu_that_never_closes_leaves_the_text_on_the_clipboard()
    {
        _focus.Verdict = FocusVerdict.Elsewhere;
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Clock.DriveAsync(Insert("hello"), _time));
        Assert.Null(_keyboard.Typed); // keys would have driven the menu
        Assert.Equal("hello", _clipboard.CurrentText);
    }

    [Fact]
    public async Task With_no_window_in_front_the_text_waits_on_the_clipboard()
    {
        _foreground.ProcessId = null; // the lock screen
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("hello"));
        Assert.Equal("hello", _clipboard.CurrentText);
    }

    [Fact]
    public async Task A_password_field_gets_nothing_not_even_the_clipboard()
    {
        _focus.Verdict = FocusVerdict.SecureField;
        Assert.Equal(InsertionOutcome.BlockedSecureField, await Insert("hunter2"));
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
        Assert.Null(_keyboard.Typed);
    }

    [Fact]
    public async Task An_elevated_window_gets_the_clipboard_because_it_would_drop_our_input()
    {
        _foreground.AcceptsSyntheticInput = false;
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("hello"));
        Assert.Equal("hello", _clipboard.CurrentText);
        Assert.Null(_keyboard.Typed);
    }

    [Fact]
    public async Task The_desktop_gets_the_clipboard_because_it_would_swallow_the_words()
    {
        _foreground.IsShellSurface = true;
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("hello"));
        Assert.Equal("hello", _clipboard.CurrentText);
        Assert.Null(_keyboard.Typed);
    }

    [Fact]
    public async Task A_failing_focus_check_still_leaves_the_text_on_the_clipboard()
    {
        _focus.Failure = new UnauthorizedAccessException("an elevated window refused UI Automation");
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("hello"));
        Assert.Equal("hello", _clipboard.CurrentText); // "copied" must be true
    }

    [Fact]
    public async Task Typing_refused_falls_back_to_a_paste()
    {
        _keyboard.TypingWorks = false;
        Assert.Equal(InsertionOutcome.Inserted, await Insert("hello"));
        Assert.Equal(1, _keyboard.Pastes);
    }

    [Fact]
    public async Task Typing_that_stops_partway_is_finished_rather_than_pasted_over()
    {
        _keyboard.StopsAfter.Enqueue(5); // the window stops taking input mid-word

        Assert.Equal(InsertionOutcome.Inserted, await Insert("Let's meet at 3."));

        Assert.Equal("Let's meet at 3.", _keyboard.Typed); // the rest, not the whole thing again
        Assert.Equal(0, _keyboard.Pastes);
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task A_window_that_will_not_take_the_rest_hands_the_whole_text_to_the_clipboard()
    {
        _keyboard.StopsAfter.Enqueue(5);
        _keyboard.StopsAfter.Enqueue(0); // and it is still refusing

        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("Let's meet at 3."));

        Assert.Equal("Let's", _keyboard.Typed);
        Assert.Equal(0, _keyboard.Pastes); // a paste would put the whole thing in a second time
        Assert.Equal("Let's meet at 3.", _clipboard.CurrentText);
    }

    [Fact]
    public async Task A_paste_keystroke_that_never_went_out_does_not_cost_the_user_their_clipboard()
    {
        _keyboard.PasteWorks = false;

        // Multi-line, so the ladder pastes first and types only after that failed.
        Assert.Equal(InsertionOutcome.Inserted, await Insert("Line one.\nLine two."));
        Assert.Equal("Line one.\nLine two.", _keyboard.Typed);

        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task A_busy_clipboard_means_the_text_is_typed_instead()
    {
        _clipboard.Locked = true;
        Assert.Equal(InsertionOutcome.Inserted, await Insert("Line one.\nLine two."));
        Assert.Equal("Line one.\nLine two.", _keyboard.Typed);
        Assert.Equal(0, _keyboard.Pastes);
    }

    [Theory]
    [InlineData("windowsterminal", true)]
    [InlineData("notepad", true)]
    [InlineData("notepad", false)]
    public async Task Failed_paste_cannot_replace_a_new_copy(string target, bool copyDuringPress)
    {
        _foreground.ProcessName = target;
        _keyboard.PasteWorks = false;
        _keyboard.TypingWorks = false;
        void Copy() => _clipboard.UserCopies("other");
        if (copyDuringPress)
        {
            _keyboard.OnPress = Copy;
        }
        else
        {
            _keyboard.OnType = Copy;
        }
        Assert.Equal(InsertionOutcome.FrontmostChanged, await Insert("two\nlines"));
        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("other", _clipboard.CurrentText);
        Assert.Equal(0, _clipboard.Restores);
    }

    [Fact]
    public async Task Failed_terminal_paste_can_keep_its_own_text()
    {
        _foreground.ProcessName = "windowsterminal";
        _keyboard.PasteWorks = false;
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("echo hello"));
        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("echo hello", _clipboard.CurrentText);
        var contents = await _clipboard.ReadIfCurrentAsync(_clipboard.SequenceNumber, TestContext.Current.CancellationToken);
        Assert.NotNull(contents);
        Assert.Null(contents.SessionMarker);
        Assert.Null(_keyboard.Typed);
    }

    [Theory]
    [InlineData(FocusVerdict.SecureField, InsertionOutcome.BlockedSecureField)]
    [InlineData(FocusVerdict.Unknown, InsertionOutcome.FrontmostChanged)]
    [InlineData(FocusVerdict.Elsewhere, InsertionOutcome.FrontmostChanged)]
    public async Task A_focus_change_after_writing_prevents_the_press_and_restores(FocusVerdict verdict, InsertionOutcome expected)
    {
        _focus.Sequence.Enqueue(FocusVerdict.InTarget);
        _focus.Verdict = verdict;
        Assert.Equal(expected, await Insert("two\nlines"));
        Assert.Equal(0, _keyboard.Pastes);
        Assert.Null(_keyboard.Typed);
        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
        Assert.Equal(1, _clipboard.Restores);
    }

    [Fact]
    public async Task A_user_copy_during_the_final_password_check_prevents_the_press()
    {
        _focus.DuringInspection = () =>
        {
            if (_focus.Inspected.Count == 2)
            {
                _clipboard.UserCopies("other");
            }
        };
        Assert.Equal(InsertionOutcome.FrontmostChanged, await Insert("two\nlines"));
        Assert.Equal(0, _keyboard.Pastes);
        Assert.Null(_keyboard.Typed);
        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("other", _clipboard.CurrentText);
    }

    [Fact]
    public async Task A_password_field_also_blocks_typing_after_a_busy_clipboard()
    {
        _clipboard.Locked = true;
        _focus.Sequence.Enqueue(FocusVerdict.InTarget);
        _focus.Verdict = FocusVerdict.SecureField;
        Assert.Equal(InsertionOutcome.BlockedSecureField, await Insert("two\nlines"));
        Assert.Null(_keyboard.Typed);
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task An_unreadable_clipboard_cannot_be_reported_as_a_copy()
    {
        _clipboard.ReadThrows = new InvalidOperationException("owner unavailable");
        Assert.Equal(InsertionOutcome.FrontmostChanged, await Insert("words", Target with { CopyOnly = true }));
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
        Assert.Null(_keyboard.Typed);
    }

    [Fact]
    public async Task A_copy_made_during_a_partial_typing_attempt_wins()
    {
        _keyboard.StopsAfter.Enqueue(2);
        _keyboard.StopsAfter.Enqueue(0);
        _keyboard.OnType = () => _clipboard.UserCopies("other");
        Assert.Equal(InsertionOutcome.FrontmostChanged, await Insert("words"));
        Assert.Equal("wo", _keyboard.Typed);
        Assert.Equal("other", _clipboard.CurrentText);
    }

    [Fact]
    public async Task Only_when_neither_paste_nor_typing_can_run_does_the_clipboard_hold_it()
    {
        _keyboard.TypingWorks = false;
        _keyboard.PasteWorks = false;
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("again"));
        Assert.Equal("again", _clipboard.CurrentText);
    }
}

public sealed class ClipboardPasterTests : IDisposable
{
    private readonly FakeClipboard _clipboard = new();
    private readonly FakeKeyboard _keyboard = new();
    private readonly FakeTimeProvider _time = new();
    private readonly ClipboardPaster _paster;

    public ClipboardPasterTests() => _paster = new ClipboardPaster(_clipboard, _keyboard, _time);

    public void Dispose() => _paster.Dispose();

    [Fact]
    public async Task The_users_clipboard_comes_back_after_the_paste()
    {
        Assert.True(await _paster.PasteAsync("transcript", PasteChord.CtrlV, CancellationToken.None));
        Assert.Equal("transcript", _clipboard.CurrentText);

        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task Two_quick_pastes_still_restore_the_users_clipboard_not_the_first_transcript()
    {
        await _paster.PasteAsync("first", PasteChord.CtrlV, CancellationToken.None);
        await _paster.PasteAsync("second", PasteChord.CtrlV, CancellationToken.None);

        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
        Assert.Equal(1, _clipboard.Restores);
    }

    [Fact]
    public async Task A_refused_second_write_still_gives_the_users_clipboard_back()
    {
        await _paster.PasteAsync("first", PasteChord.CtrlV, CancellationToken.None);
        _clipboard.WritesRefused = true;

        Assert.False(await _paster.PasteAsync("second", PasteChord.CtrlV, CancellationToken.None));
        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;

        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task A_refused_copy_still_gives_the_users_clipboard_back()
    {
        await _paster.PasteAsync("first", PasteChord.CtrlV, CancellationToken.None);
        _clipboard.WritesRefused = true;

        Assert.False(await _paster.CopyOnlyAsync("second", TestContext.Current.CancellationToken));
        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;

        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task A_copy_the_user_made_in_the_meantime_wins()
    {
        await _paster.PasteAsync("transcript", PasteChord.CtrlV, CancellationToken.None);
        _clipboard.UserCopies("something new");

        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("something new", _clipboard.CurrentText);
        Assert.Equal(0, _clipboard.Restores);
    }

    [Fact]
    public async Task An_empty_clipboard_is_restored_as_empty()
    {
        var empty = new FakeClipboard(userText: null);
        using var paster = new ClipboardPaster(empty, _keyboard, _time);
        await paster.PasteAsync("transcript", PasteChord.CtrlV, CancellationToken.None);

        _time.Advance(ClipboardPaster.RestoreDelay);
        await paster.RestoreTask;
        Assert.Null(empty.CurrentText);
    }

    [Fact]
    public async Task A_locked_clipboard_is_never_overwritten()
    {
        _clipboard.Locked = true;
        Assert.False(await _paster.PasteAsync("transcript", PasteChord.CtrlV, CancellationToken.None));
        Assert.Equal(0, _keyboard.Pastes);
    }

    [Fact]
    public async Task A_failed_keystroke_still_gives_the_users_clipboard_back()
    {
        _keyboard.PasteWorks = false;
        Assert.False(await _paster.PasteAsync("transcript", PasteChord.CtrlV, CancellationToken.None));

        // The caller types the text or re-copies it; either way a transcript
        // nobody pasted must not keep the user's own clipboard.
        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task A_clipboard_that_throws_during_the_restore_does_not_fault_the_task()
    {
        await _paster.PasteAsync("transcript", PasteChord.CtrlV, CancellationToken.None);
        _clipboard.ReadThrows = new InvalidOperationException("another app has the clipboard");

        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask; // nobody awaits this in the app: it must not fault

        Assert.True(_paster.RestoreTask.IsCompletedSuccessfully);
        Assert.Equal("transcript", _clipboard.CurrentText); // the safe end: the words stay put
    }

    [Fact]
    public async Task Copy_only_stays_and_cancels_a_pending_restore()
    {
        await _paster.PasteAsync("transcript", PasteChord.CtrlV, CancellationToken.None);
        await _paster.CopyOnlyAsync("keep me", TestContext.Current.CancellationToken);

        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("keep me", _clipboard.CurrentText);
        Assert.Equal(0, _clipboard.Restores);
    }
}
