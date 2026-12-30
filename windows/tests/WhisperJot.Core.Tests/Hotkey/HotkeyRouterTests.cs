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

using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;

namespace WhisperJot.Core.Tests.Hotkey;

/// <summary>The macOS HotkeyRouterTests, in Windows terms (virtual-key ids, pass-through dictation key).</summary>
public sealed class HotkeyRouterTests
{
    private const int RightCtrl = 0xA3;
    private const int RightAlt = 0xA5;
    private const int LeftShift = 0xA0;
    private const int Space = 0x20;
    private const int Esc = 0x1B;
    private const int LetterA = 0x41;

    private readonly HotkeyRouter _router = new(HotkeyKey.RightControl);

    private static TimeSpan At(double seconds) => TimeSpan.FromSeconds(seconds);

    private RouteDecision Hotkey(bool down, double at, int id = RightCtrl) => down
        ? _router.KeyDown(new KeyStroke(KeyClass.Hotkey, id), At(at))
        : _router.KeyUp(new KeyStroke(KeyClass.Hotkey, id), At(at));

    private RouteDecision Down(KeyClass keyClass, int id, double at, bool otherModifiers = false) =>
        _router.KeyDown(new KeyStroke(keyClass, id, otherModifiers), At(at));

    private RouteDecision Up(KeyClass keyClass, int id, double at = 0) =>
        _router.KeyUp(new KeyStroke(keyClass, id), At(at));

    [Fact]
    public void The_dictation_key_drives_the_grammar_and_still_reaches_apps()
    {
        var down = Hotkey(true, 0);
        Assert.False(down.Consume); // Right-Ctrl shortcuts keep working
        Assert.Equal(HotkeyIntent.Begin, down.Effects.Intent);
        Assert.Equal(HotkeyIntent.Finalize, Hotkey(false, 1).Effects.Intent);
    }

    [Fact]
    public void The_dictation_keys_own_autorepeat_is_ignored()
    {
        Hotkey(true, 0);
        Down(KeyClass.Space, Space, 0.5);
        Assert.IsType<HotkeyPhase.Locked>(_router.Processor.Phase);
        // Windows repeats a held modifier as more key-downs; one must not read as "press again to stop".
        var echo = Hotkey(true, 0.9);
        Assert.Null(echo.Effects.Intent);
        Assert.True(_router.Processor.IsSessionActive);
    }

    [Fact]
    public void Another_modifier_is_neither_a_gesture_nor_an_accidental_chord()
    {
        Hotkey(true, 0);
        var shift = Down(KeyClass.Modifier, LeftShift, 0.1);
        Assert.False(shift.Consume);
        Assert.Null(shift.Effects.Intent);
        Assert.Equal(HotkeyIntent.Finalize, Hotkey(false, 1).Effects.Intent);
    }

    [Fact]
    public void Typing_outside_a_session_passes_untouched()
    {
        Assert.Equal(RouteDecision.Pass, Down(KeyClass.Other, LetterA, 0));
        Assert.False(Down(KeyClass.Escape, Esc, 1).Consume); // Esc is only ours while dictating
        Assert.False(Down(KeyClass.Space, Space, 2).Consume);
    }

    [Fact]
    public void A_quick_ctrl_space_passes_through_to_the_input_method()
    {
        Hotkey(true, 0);
        var space = Down(KeyClass.Space, Space, 0.1);
        Assert.False(space.Consume); // Ctrl+Space belongs to the system
        Assert.Equal(HotkeyIntent.AbortAccidental, space.Effects.Intent);
    }

    [Fact]
    public void A_held_key_then_space_locks_and_the_space_is_consumed()
    {
        Hotkey(true, 0);
        var space = Down(KeyClass.Space, Space, 0.6);
        Assert.True(space.Consume);
        Assert.Equal(HotkeyIntent.LockIn, space.Effects.Intent);
    }

    [Fact]
    public void Space_with_another_modifier_is_never_the_lock()
    {
        Hotkey(true, 0);
        var chord = Down(KeyClass.Space, Space, 3, otherModifiers: true);
        Assert.False(chord.Consume);
        Assert.NotEqual(HotkeyIntent.LockIn, chord.Effects.Intent);
    }

    [Fact]
    public void A_resync_feeds_a_release_lost_while_the_hook_was_off()
    {
        Hotkey(true, 0);
        Assert.Equal(HotkeyIntent.Finalize, _router.Resync(keyPhysicallyDown: false, At(3)).Intent);
        Assert.False(_router.KeyIsDown);
        Assert.False(_router.IsTrackedDown(RightCtrl));
        Assert.False(_router.Processor.IsSessionActive); // recording must not run forever
        Assert.False(Down(KeyClass.Space, Space, 4).Consume); // Space types again
        Assert.Equal(HotkeyIntent.Begin, Hotkey(true, 5).Effects.Intent); // the next press is a press
    }

    [Theory]
    [InlineData(KeyClass.Space, Space, 0.1)]
    [InlineData(KeyClass.Space, Space, 0.6)]
    [InlineData(KeyClass.Escape, Esc, 0.6)]
    [InlineData(KeyClass.Other, LetterA, 0.1)]
    public void Repairing_a_lost_binding_release_keeps_passed_keys_held(KeyClass keyClass, int id, double delay)
    {
        Assert.Equal(RouteDecision.Pass, Down(keyClass, id, 0));
        Hotkey(true, 1);
        _router.ForgetReleasedKeys(key => key == id);
        Assert.Equal(HotkeyIntent.Finalize, _router.Resync(keyPhysicallyDown: false, At(2)).Intent);

        Assert.Equal(HotkeyIntent.Begin, Hotkey(true, 3).Effects.Intent);
        Assert.Equal(RouteDecision.Pass, Down(keyClass, id, 3 + delay));
        Assert.Equal(RouteDecision.Pass, Up(keyClass, id, 3.8));
        Assert.Equal(HotkeyIntent.Finalize, Hotkey(false, 4).Effects.Intent);
    }

    [Fact]
    public void A_resync_with_the_key_still_held_changes_nothing()
    {
        Hotkey(true, 0);
        Assert.Null(_router.Resync(keyPhysicallyDown: true, At(3)).Intent);
        Assert.True(_router.Processor.IsKeyHeld);
        Assert.Equal(HotkeyIntent.Finalize, Hotkey(false, 4).Effects.Intent);
    }

    [Fact]
    public void A_resync_never_synthesizes_a_press()
    {
        Assert.Null(_router.Resync(keyPhysicallyDown: true, At(1)).Intent);
        Assert.False(_router.Processor.IsSessionActive);
    }

    [Fact]
    public void A_resync_after_a_space_lock_releases_the_edge_but_keeps_the_lock()
    {
        Hotkey(true, 0);
        Down(KeyClass.Space, Space, 0.5);
        Assert.Null(_router.Resync(keyPhysicallyDown: false, At(3)).Intent);
        Assert.True(_router.Processor.IsSessionActive); // still hands-free
        Assert.Equal(HotkeyIntent.Finalize, Hotkey(true, 5).Effects.Intent);
    }

    [Fact]
    public void Esc_repeats_and_release_stay_ours_once_swallowed()
    {
        Hotkey(true, 0);
        Assert.True(Down(KeyClass.Escape, Esc, 0.5).Consume);
        Assert.True(Down(KeyClass.Escape, Esc, 1.0).Consume); // vim must not see the echo
        Assert.True(Down(KeyClass.Escape, Esc, 1.05).Consume);
        Assert.True(Up(KeyClass.Escape, Esc).Consume); // nor the release of a press it never saw
        Assert.False(Up(KeyClass.Escape, Esc).Consume); // one release per swallowed press
        Assert.False(Down(KeyClass.Escape, Esc, 2).Consume); // after the cancel, Esc is the app's again
        Assert.False(Up(KeyClass.Escape, Esc).Consume);
    }

    [Fact]
    public void A_locking_spaces_autorepeat_does_not_type()
    {
        Hotkey(true, 0);
        Assert.True(Down(KeyClass.Space, Space, 0.5).Consume);
        var echo = Down(KeyClass.Space, Space, 1.0);
        Assert.True(echo.Consume);
        Assert.Null(echo.Effects.Intent); // echoes never re-fire the gesture
        Assert.True(Up(KeyClass.Space, Space).Consume);
    }

    [Fact]
    public void Esc_cancels_an_external_session_and_its_repeats_are_swallowed()
    {
        _router.UpdateSession(new HotkeySession(-1, null));
        var esc = Down(KeyClass.Escape, Esc, 0);
        Assert.True(esc.Consume);
        Assert.Equal(HotkeyIntent.Cancel, esc.Effects.Intent);
        Assert.True(Down(KeyClass.Escape, Esc, 0.5).Consume);
        Assert.True(Up(KeyClass.Escape, Esc).Consume);
    }

    [Fact]
    public void Letting_go_after_the_recording_ended_by_itself_says_nothing()
    {
        var press = Hotkey(true, 0).Effects.Press;
        _router.UpdateSession(new HotkeySession(null, press)); // the cap, or an unplugged mic
        Assert.Null(Hotkey(false, 600).Effects.Intent);
        Assert.Equal(HotkeyIntent.Begin, Hotkey(true, 601).Effects.Intent);
    }

    [Fact]
    public void A_key_held_from_before_the_session_neither_aborts_nor_is_eaten()
    {
        Down(KeyClass.Other, LetterA, 0); // pressed before the dictation key
        Hotkey(true, 0.1);
        var echo = Down(KeyClass.Other, LetterA, 0.2);
        Assert.False(echo.Consume);
        Assert.Null(echo.Effects.Intent); // a held key must not abort the session
        Assert.False(Up(KeyClass.Other, LetterA).Consume);
    }

    [Fact]
    public void A_stale_swallowed_entry_clears_on_the_next_fresh_press()
    {
        Hotkey(true, 0);
        Down(KeyClass.Escape, Esc, 0.5); // its release is lost (hook off)
        _router.Resync(keyPhysicallyDown: false, At(1));
        // Resync only knows the modifier was released. After an absence the
        // hook explicitly retires swallowed keys that are no longer down.
        _router.ForgetReleasedKeys(_ => false, afterAbsence: true);
        Assert.False(Down(KeyClass.Escape, Esc, 3).Consume); // no session: a fresh Esc is the app's
        Assert.False(Up(KeyClass.Escape, Esc).Consume);
    }

    [Fact]
    public void A_retired_double_tap_timer_cannot_close_a_new_window_on_the_same_recording()
    {
        _router.DoubleTapLockEnabled = true;
        Hotkey(true, 0);
        var first = Hotkey(false, 0.05).Effects;
        Hotkey(true, 1);
        var next = Hotkey(false, 1.05).Effects;
        Assert.Equal(first.Press, next.Press);
        Assert.NotEqual(first.TimerId, next.TimerId);
        Assert.Null(_router.DoubleTapTimeout(first, At(1.1)).Intent);
        Assert.Equal(HotkeyIntent.LockIn, Hotkey(true, 1.15).Effects.Intent);
    }

    [Fact]
    public void A_release_lost_while_the_hook_was_off_is_forgotten_on_reinstall()
    {
        Down(KeyClass.Space, Space, 0); // its release is lost
        _router.ForgetReleasedKeys(_ => false);

        Hotkey(true, 1);
        var space = Down(KeyClass.Space, Space, 1.6); // a fresh press, not an autorepeat
        Assert.True(space.Consume);
        Assert.Equal(HotkeyIntent.LockIn, space.Effects.Intent);
    }

    [Fact]
    public void Changing_the_key_mid_hold_ends_the_press_and_keeps_the_words()
    {
        Hotkey(true, 0);
        Assert.Equal(HotkeyIntent.Finalize, _router.SetKey(HotkeyKey.RightAlt, At(2)).Intent);
        Assert.False(_router.Processor.IsSessionActive);
        // The old key's release now classifies as an ordinary modifier.
        Assert.Equal(RouteDecision.Pass, Up(KeyClass.Modifier, RightCtrl, 2.5));
        Assert.Equal(HotkeyIntent.Begin, Hotkey(true, 3, RightAlt).Effects.Intent);
    }

    [Fact]
    public void Re_applying_the_same_key_mid_hold_changes_nothing()
    {
        Hotkey(true, 0);
        Assert.Null(_router.SetKey(HotkeyKey.RightControl, At(1)).Intent);
        Assert.True(_router.Processor.IsKeyHeld);
        Assert.Equal(HotkeyIntent.Finalize, Hotkey(false, 2).Effects.Intent);
    }

    [Fact]
    public void Esc_during_a_session_is_consumed_and_cancels()
    {
        Hotkey(true, 0);
        var esc = Down(KeyClass.Escape, Esc, 0.5);
        Assert.True(esc.Consume);
        Assert.Equal(HotkeyIntent.Cancel, esc.Effects.Intent);
    }
}

public sealed class HotkeySessionSyncTests
{
    [Fact]
    public void Esc_is_claimed_only_while_a_cancel_would_do_something()
    {
        Assert.True(HotkeySessionSync.EscCancels(new DictationState.Warming()));
        Assert.True(HotkeySessionSync.EscCancels(new DictationState.Recording(true)));
        Assert.True(HotkeySessionSync.EscCancels(new DictationState.Finalizing()));
        Assert.True(HotkeySessionSync.EscCancels(new DictationState.Transcribing()));
        // The text exists while it is being placed; Esc there belongs to the app in front.
        Assert.False(HotkeySessionSync.EscCancels(new DictationState.Inserting()));
        Assert.False(HotkeySessionSync.EscCancels(new DictationState.Idle()));
        Assert.False(HotkeySessionSync.EscCancels(new DictationState.Done(DictationOutcome.Inserted)));
    }

    [Fact]
    public void A_refused_begin_resets_the_grammar_except_for_a_hands_free_stop()
    {
        Assert.True(HotkeySessionSync.ShouldResetGrammar(new DictationState.Transcribing()));
        Assert.True(HotkeySessionSync.ShouldResetGrammar(new DictationState.Recording(false)));
        Assert.False(HotkeySessionSync.ShouldResetGrammar(new DictationState.Recording(true)));
        Assert.False(HotkeySessionSync.ShouldResetGrammar(new DictationState.Warming(), handsFreePending: true));
        Assert.True(HotkeySessionSync.ShouldResetGrammar(new DictationState.Warming(), handsFreePending: false));
    }

    [Fact]
    public void The_grammar_session_ends_when_capture_stops_and_no_new_one_started()
    {
        DictationState recording = new DictationState.Recording(true);
        DictationState finalizing = new DictationState.Finalizing();
        DictationState warming = new DictationState.Warming();

        Assert.True(HotkeySessionSync.ShouldEndGrammarSession(recording, finalizing, live: finalizing));
        Assert.False(HotkeySessionSync.ShouldEndGrammarSession(recording, finalizing, live: warming)); // a late notice
        Assert.False(HotkeySessionSync.ShouldEndGrammarSession(warming, recording, live: recording));
        Assert.False(HotkeySessionSync.ShouldEndGrammarSession(finalizing, new DictationState.Transcribing(), live: finalizing));
    }
}
