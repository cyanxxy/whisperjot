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

    public Task<ClipboardContents?> ReadAsync(CancellationToken cancellationToken = default) => Task.FromResult(Locked ? null : _contents);

    public Task<bool> WriteTextAsync(string text, string? sessionMarker, CancellationToken cancellationToken = default)
    {
        if (Locked)
        {
            return Task.FromResult(false);
        }
        _contents = Text(text) with { SessionMarker = sessionMarker };
        SequenceNumber++;
        return Task.FromResult(true);
    }

    public Task<bool> RestoreAsync(ClipboardContents contents, CancellationToken cancellationToken = default)
    {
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

    private static ClipboardContents Text(string text) => new([new ClipboardFormatData(13, Encoding.UTF8.GetBytes(text))]);
}

internal sealed class FakeKeyboard : IKeyboardOutput
{
    public bool TypingWorks { get; set; } = true;

    public bool PasteWorks { get; set; } = true;

    public string? Typed { get; private set; }

    public int Pastes { get; private set; }

    public Task<bool> TypeTextAsync(string text, CancellationToken cancellationToken)
    {
        if (TypingWorks)
        {
            Typed = text;
        }
        return Task.FromResult(TypingWorks);
    }

    public Task<bool> PressPasteAsync(CancellationToken cancellationToken)
    {
        if (PasteWorks)
        {
            Pastes++;
        }
        return Task.FromResult(PasteWorks);
    }
}

internal sealed class FakeFocus(FocusVerdict verdict) : IFocusInspector
{
    public FocusVerdict Verdict { get; set; } = verdict;

    public Action? DuringInspection { get; set; }

    public Exception? Failure { get; set; }

    public Task<FocusVerdict> InspectAsync(DictationContext context, CancellationToken cancellationToken)
    {
        DuringInspection?.Invoke();
        return Failure is null ? Task.FromResult(Verdict) : Task.FromException<FocusVerdict>(Failure);
    }
}

internal sealed class FakeForeground : IForegroundWindow
{
    public int? ProcessId { get; set; } = 42;

    public bool AcceptsSyntheticInput { get; set; } = true;
}

public sealed class InsertionCoordinatorTests : IDisposable
{
    private static readonly DictationContext Target = new("notepad", "Notepad", 42);

    private readonly FakeClipboard _clipboard = new();
    private readonly FakeKeyboard _keyboard = new();
    private readonly FakeFocus _focus = new(FocusVerdict.InTarget);
    private readonly FakeForeground _foreground = new();
    private readonly FakeTimeProvider _time = new();
    private readonly ClipboardPaster _paster;
    private readonly InsertionCoordinator _ladder;

    public InsertionCoordinatorTests()
    {
        _paster = new ClipboardPaster(_clipboard, _keyboard, _time);
        _ladder = new InsertionCoordinator(_paster, _keyboard, _focus, _foreground);
    }

    public void Dispose() => _paster.Dispose();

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
    public async Task Terminals_are_pasted_even_when_their_focus_cannot_be_read()
    {
        _focus.Verdict = FocusVerdict.Unknown;
        _foreground.ProcessId = 7;
        var terminal = new DictationContext("windowsterminal", "Terminal", 7);
        Assert.Equal(InsertionOutcome.Inserted, await Insert("git status", terminal));
        Assert.Null(_keyboard.Typed);
        Assert.Equal(1, _keyboard.Pastes);
    }

    [Fact]
    public async Task Unknown_focus_elsewhere_falls_back_to_the_clipboard()
    {
        _focus.Verdict = FocusVerdict.Unknown;
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("hello"));
        Assert.Equal("hello", _clipboard.CurrentText);
        Assert.Null(_keyboard.Typed);
    }

    [Fact]
    public async Task A_changed_foreground_never_gets_a_blind_insert()
    {
        _foreground.ProcessId = 99;
        Assert.Equal(InsertionOutcome.FrontmostChanged, await Insert("hello"));
        Assert.Equal("hello", _clipboard.CurrentText); // the chip offers it
        Assert.Null(_keyboard.Typed);
        Assert.Equal(0, _keyboard.Pastes);
    }

    [Fact]
    public async Task A_switch_during_focus_inspection_is_caught_by_the_re_check()
    {
        _focus.DuringInspection = () => _foreground.ProcessId = 99; // Alt+Tab mid-flight
        Assert.Equal(InsertionOutcome.FrontmostChanged, await Insert("hello"));
        Assert.Null(_keyboard.Typed);
    }

    [Fact]
    public async Task Proven_focus_theft_is_treated_like_a_changed_foreground()
    {
        _focus.Verdict = FocusVerdict.Elsewhere;
        Assert.Equal(InsertionOutcome.FrontmostChanged, await Insert("hello"));
        Assert.Null(_keyboard.Typed);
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
    public async Task A_failing_focus_check_still_leaves_the_text_on_the_clipboard()
    {
        _focus.Failure = new UnauthorizedAccessException("an elevated window refused UI Automation");
        Assert.Equal(InsertionOutcome.FellBackToClipboard, await Insert("hello"));
        Assert.Equal("hello", _clipboard.CurrentText); // "copied" must be true
    }

    [Fact]
    public async Task Typing_refused_falls_back_to_a_paste_then_the_clipboard()
    {
        _keyboard.TypingWorks = false;
        Assert.Equal(InsertionOutcome.Inserted, await Insert("hello"));
        Assert.Equal(1, _keyboard.Pastes);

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
        Assert.True(await _paster.PasteAsync("transcript", CancellationToken.None));
        Assert.Equal("transcript", _clipboard.CurrentText);

        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
    }

    [Fact]
    public async Task Two_quick_pastes_still_restore_the_users_clipboard_not_the_first_transcript()
    {
        await _paster.PasteAsync("first", CancellationToken.None);
        await _paster.PasteAsync("second", CancellationToken.None);

        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("user's clipboard", _clipboard.CurrentText);
        Assert.Equal(1, _clipboard.Restores);
    }

    [Fact]
    public async Task A_copy_the_user_made_in_the_meantime_wins()
    {
        await _paster.PasteAsync("transcript", CancellationToken.None);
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
        await paster.PasteAsync("transcript", CancellationToken.None);

        _time.Advance(ClipboardPaster.RestoreDelay);
        await paster.RestoreTask;
        Assert.Null(empty.CurrentText);
    }

    [Fact]
    public async Task A_locked_clipboard_is_never_overwritten()
    {
        _clipboard.Locked = true;
        Assert.False(await _paster.PasteAsync("transcript", CancellationToken.None));
        Assert.Equal(0, _keyboard.Pastes);
    }

    [Fact]
    public async Task A_failed_keystroke_leaves_the_transcript_on_the_clipboard_without_a_restore()
    {
        _keyboard.PasteWorks = false;
        Assert.False(await _paster.PasteAsync("transcript", CancellationToken.None));
        _time.Advance(ClipboardPaster.RestoreDelay * 2);
        Assert.Equal("transcript", _clipboard.CurrentText);
    }

    [Fact]
    public async Task Copy_only_stays_and_cancels_a_pending_restore()
    {
        await _paster.PasteAsync("transcript", CancellationToken.None);
        await _paster.CopyOnlyAsync("keep me", TestContext.Current.CancellationToken);

        _time.Advance(ClipboardPaster.RestoreDelay);
        await _paster.RestoreTask;
        Assert.Equal("keep me", _clipboard.CurrentText);
        Assert.Equal(0, _clipboard.Restores);
    }
}
