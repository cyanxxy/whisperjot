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

namespace WhisperJot.Core.Tests.Hotkey;

/// <summary>The keyboard as the hook drives it: physical keys in, gestures and consume decisions out.</summary>
public sealed class HotkeyKeyboardTests
{
    private const int LeftCtrl = 0xA2;
    private const int RightCtrl = 0xA3;
    private const int LeftAlt = 0xA4;
    private const int LeftWin = 0x5B;
    private const int Space = 0x20;
    private const int Esc = 0x1B;
    private const int LetterC = 0x43;

    private readonly HashSet<PhysicalKey> _held = [];

    private static TimeSpan At(double seconds) => TimeSpan.FromSeconds(seconds);

    private HotkeyKeyboard Keyboard(HotkeyKey key) => new(key, _held.Contains);

    private KeyboardDecision Down(HotkeyKeyboard keyboard, PhysicalKey key, int id, double at)
    {
        var decision = keyboard.KeyDown(key, id, At(at));
        _held.Add(key); // as GetAsyncKeyState reads it: the state before this event
        return decision;
    }

    private KeyboardDecision Up(HotkeyKeyboard keyboard, PhysicalKey key, int id, double at)
    {
        var decision = keyboard.KeyUp(key, id, At(at));
        _held.Remove(key);
        return decision;
    }

    [Fact]
    public void Every_key_can_be_picked_and_says_how_it_works()
    {
        // A key the enum has but the policy list does not is a key Settings never offers.
        Assert.Equal(Enum.GetValues<HotkeyKey>().Length, HotkeyKeyPolicy.All.Count);
        Assert.Contains("Hold Ctrl, then press Space", HotkeyKey.ControlSpace.HowToUse(), StringComparison.Ordinal);
        Assert.Contains("Hold Alt, then press Space", HotkeyKey.AltSpace.HowToUse(), StringComparison.Ordinal);
        Assert.Contains("then press Win", HotkeyKey.ControlWin.HowToUse(), StringComparison.Ordinal);
        Assert.Contains("briefly starts the microphone", HotkeyKey.LeftControl.HowToUse(), StringComparison.Ordinal);
        Assert.StartsWith("Hold Right Ctrl and speak", HotkeyKey.RightControl.HowToUse(), StringComparison.Ordinal);
    }

    [Fact]
    public void Left_ctrl_dictates_and_still_reaches_apps()
    {
        var keyboard = Keyboard(HotkeyKey.LeftControl);
        var down = Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Assert.False(down.Consume);
        Assert.Equal(HotkeyIntent.Begin, down.Effects.Intent);
        Assert.Equal(HotkeyIntent.Finalize, Up(keyboard, PhysicalKey.LeftControl, LeftCtrl, 2).Effects.Intent);
    }

    [Fact]
    public void A_left_ctrl_shortcut_cancels_the_young_session_and_works_as_meant()
    {
        var keyboard = Keyboard(HotkeyKey.LeftControl);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        var c = Down(keyboard, PhysicalKey.Other, LetterC, 0.1);
        Assert.False(c.Consume); // Ctrl+C copies
        Assert.Equal(HotkeyIntent.AbortAccidental, c.Effects.Intent); // silent: no sound, nothing stored
    }

    [Fact]
    public void Right_ctrl_is_not_the_left_ctrl_binding()
    {
        var keyboard = Keyboard(HotkeyKey.LeftControl);
        Assert.Null(Down(keyboard, PhysicalKey.RightControl, RightCtrl, 0).Effects.Intent);
    }

    [Fact]
    public void An_alt_key_release_is_masked_so_the_menu_bar_stays_closed()
    {
        var keyboard = Keyboard(HotkeyKey.LeftAlt);
        Down(keyboard, PhysicalKey.LeftAlt, LeftAlt, 0);
        var up = Up(keyboard, PhysicalKey.LeftAlt, LeftAlt, 2);
        Assert.True(up.MaskMenu);
        Assert.True(up.Consume);
        Assert.Equal(HotkeyIntent.Finalize, up.Effects.Intent);
    }

    [Fact]
    public void A_ctrl_release_needs_no_mask()
    {
        var keyboard = Keyboard(HotkeyKey.RightControl);
        Down(keyboard, PhysicalKey.RightControl, RightCtrl, 0);
        Assert.False(Up(keyboard, PhysicalKey.RightControl, RightCtrl, 2).MaskMenu);
    }

    [Fact]
    public void A_combo_starts_only_when_complete_and_swallows_its_second_key()
    {
        var keyboard = Keyboard(HotkeyKey.ControlSpace);
        var ctrl = Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Assert.False(ctrl.Consume);
        Assert.Null(ctrl.Effects.Intent); // Ctrl alone is nothing

        var space = Down(keyboard, PhysicalKey.Space, Space, 0.2);
        Assert.True(space.Consume); // no input-method switch
        Assert.Equal(HotkeyIntent.Begin, space.Effects.Intent);
        Assert.True(Down(keyboard, PhysicalKey.Space, Space, 0.7).Consume); // its autorepeat
        Assert.True(Up(keyboard, PhysicalKey.Space, Space, 1).Consume); // and its release

        var ctrlUp = Up(keyboard, PhysicalKey.LeftControl, LeftCtrl, 3);
        Assert.False(ctrlUp.Consume);
        Assert.Equal(HotkeyIntent.Finalize, ctrlUp.Effects.Intent);
    }

    [Fact]
    public void A_hook_reinstall_mid_hold_does_not_turn_the_held_space_into_a_lock()
    {
        var keyboard = Keyboard(HotkeyKey.ControlSpace);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Down(keyboard, PhysicalKey.Space, Space, 0.2); // swallowed: Windows never sees it down
        keyboard.ForgetReleasedKeys(id => id == LeftCtrl);

        var repeat = Down(keyboard, PhysicalKey.Space, Space, 2);

        Assert.True(repeat.Consume);
        Assert.Null(repeat.Effects.Intent);
    }

    [Fact]
    public void A_hook_reinstall_keeps_a_swallowed_space_lock_from_firing_again()
    {
        var keyboard = Keyboard(HotkeyKey.RightControl);
        Down(keyboard, PhysicalKey.RightControl, RightCtrl, 0);
        Assert.Equal(HotkeyIntent.LockIn, Down(keyboard, PhysicalKey.Space, Space, 1).Effects.Intent);
        keyboard.ForgetReleasedKeys(id => id == RightCtrl);

        var repeat = Down(keyboard, PhysicalKey.Space, Space, 2);

        Assert.True(repeat.Consume); // still the swallowed press's echo: no Space reaches the app
        Assert.Null(repeat.Effects.Intent);
    }

    [Fact]
    public void After_an_unlock_a_swallowed_key_whose_release_was_lost_is_forgotten()
    {
        var keyboard = Keyboard(HotkeyKey.ControlSpace);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Down(keyboard, PhysicalKey.Space, Space, 0.2);
        // Win+L: both releases happen on the secure desktop, unseen.
        _held.Clear();
        keyboard.ForgetReleasedKeys(_ => false, afterAbsence: true);
        Assert.Equal(HotkeyIntent.Finalize, keyboard.Resync(At(60)).Intent);

        Assert.False(Down(keyboard, PhysicalKey.Space, Space, 60).Consume); // the user's Space, typed
    }

    [Fact]
    public void Ordinary_shortcuts_never_touch_a_combo()
    {
        var keyboard = Keyboard(HotkeyKey.ControlSpace);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        var c = Down(keyboard, PhysicalKey.Other, LetterC, 0.1);
        Assert.False(c.Consume);
        Assert.Null(c.Effects.Intent);
        Assert.False(keyboard.Router.Processor.IsSessionActive);
    }

    [Fact]
    public void Space_then_ctrl_is_typing_not_the_combo()
    {
        var keyboard = Keyboard(HotkeyKey.ControlSpace);
        var space = Down(keyboard, PhysicalKey.Space, Space, 0);
        Assert.False(space.Consume);
        Assert.Null(Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0.1).Effects.Intent);
    }

    [Fact]
    public void A_combo_with_an_extra_modifier_is_someone_elses_shortcut()
    {
        var keyboard = Keyboard(HotkeyKey.ControlSpace);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Down(keyboard, PhysicalKey.LeftAlt, LeftAlt, 0.05);
        var space = Down(keyboard, PhysicalKey.Space, Space, 0.1);
        Assert.False(space.Consume);
        Assert.False(keyboard.Router.Processor.IsSessionActive);
    }

    [Fact]
    public void Another_space_while_the_modifier_is_held_locks_hands_free()
    {
        var keyboard = Keyboard(HotkeyKey.ControlSpace);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Down(keyboard, PhysicalKey.Space, Space, 0.1);
        Up(keyboard, PhysicalKey.Space, Space, 0.3);

        var again = Down(keyboard, PhysicalKey.Space, Space, 0.5);
        Assert.True(again.Consume);
        Assert.Equal(HotkeyIntent.LockIn, again.Effects.Intent);
        Up(keyboard, PhysicalKey.Space, Space, 0.6);
        Assert.Null(Up(keyboard, PhysicalKey.LeftControl, LeftCtrl, 1).Effects.Intent); // still recording

        // The combo again stops it.
        Down(keyboard, PhysicalKey.RightControl, RightCtrl, 5);
        Assert.Equal(HotkeyIntent.Finalize, Down(keyboard, PhysicalKey.Space, Space, 5.1).Effects.Intent);
    }

    [Fact]
    public void Either_ctrl_holds_the_combo_until_both_are_up()
    {
        var keyboard = Keyboard(HotkeyKey.ControlWin);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Assert.Equal(HotkeyIntent.Begin, Down(keyboard, PhysicalKey.LeftWin, LeftWin, 0.1).Effects.Intent);
        Down(keyboard, PhysicalKey.RightControl, RightCtrl, 1);
        Assert.Null(Up(keyboard, PhysicalKey.LeftControl, LeftCtrl, 2).Effects.Intent);
        Assert.Equal(HotkeyIntent.Finalize, Up(keyboard, PhysicalKey.RightControl, RightCtrl, 3).Effects.Intent);
    }

    [Fact]
    public void The_win_key_of_a_combo_never_opens_start()
    {
        var keyboard = Keyboard(HotkeyKey.ControlWin);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Assert.True(Down(keyboard, PhysicalKey.LeftWin, LeftWin, 0.1).Consume);
        Assert.True(Up(keyboard, PhysicalKey.LeftWin, LeftWin, 2).Consume);
    }

    [Fact]
    public void An_alt_combo_masks_the_alt_release()
    {
        var keyboard = Keyboard(HotkeyKey.AltSpace);
        Down(keyboard, PhysicalKey.LeftAlt, LeftAlt, 0);
        Down(keyboard, PhysicalKey.Space, Space, 0.1);
        Up(keyboard, PhysicalKey.Space, Space, 0.5);
        var up = Up(keyboard, PhysicalKey.LeftAlt, LeftAlt, 2);
        Assert.True(up.MaskMenu);
        Assert.Equal(HotkeyIntent.Finalize, up.Effects.Intent);
    }

    [Fact]
    public void Esc_cancels_a_combo_session()
    {
        var keyboard = Keyboard(HotkeyKey.ControlSpace);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Down(keyboard, PhysicalKey.Space, Space, 0.1);
        var esc = Down(keyboard, PhysicalKey.Escape, Esc, 2);
        Assert.True(esc.Consume);
        Assert.Equal(HotkeyIntent.Cancel, esc.Effects.Intent);
    }

    [Fact]
    public void A_missed_modifier_release_is_repaired_on_resync()
    {
        var keyboard = Keyboard(HotkeyKey.ControlSpace);
        Down(keyboard, PhysicalKey.LeftControl, LeftCtrl, 0);
        Down(keyboard, PhysicalKey.Space, Space, 0.1);
        _held.Clear(); // the releases happened while the hook was off
        Assert.Equal(HotkeyIntent.Finalize, keyboard.Resync(At(3)).Intent);
    }
}
