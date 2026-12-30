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

namespace WhisperJot.Core.Hotkey;

/// <summary>A physical key as the hook sees it, before the binding gives it a meaning.</summary>
public enum PhysicalKey
{
    /// <summary>Left Ctrl (not the phantom one an AltGr layout sends with Right Alt).</summary>
    LeftControl,
    /// <summary>Right Ctrl.</summary>
    RightControl,
    /// <summary>Left Alt.</summary>
    LeftAlt,
    /// <summary>Right Alt (AltGr on some layouts).</summary>
    RightAlt,
    /// <summary>Left Win.</summary>
    LeftWin,
    /// <summary>Right Win.</summary>
    RightWin,
    /// <summary>Space.</summary>
    Space,
    /// <summary>Esc.</summary>
    Escape,
    /// <summary>Shift, Caps Lock, AltGr's phantom Ctrl: never part of a binding.</summary>
    OtherModifier,
    /// <summary>Everything else.</summary>
    Other,
}

/// <summary>What the hook must do with one event.</summary>
/// <param name="Consume">True: the event never reaches any app.</param>
/// <param name="Effects">What to tell the coordinator and the timer.</param>
/// <param name="MaskMenu">
/// The event is an Alt release that would open the focused app's menu bar: swallow
/// it and replay it behind the menu-mask key.
/// </param>
public readonly record struct KeyboardDecision(bool Consume, HotkeyEffects Effects, bool MaskMenu = false);

/// <summary>
/// Turns physical key events into the grammar's strokes for the configured
/// dictation key, one key or a combo. Pure apart from its own state, so the
/// hook stays a thin shell. Not thread-safe; owned by the hook's thread.
/// </summary>
/// <remarks>
/// A combo (Ctrl+Space, say) starts only when the modifier is held and the
/// second key then goes down, so ordinary shortcuts never touch the
/// microphone. That second key is swallowed, press, repeats and release, so
/// Ctrl+Space never switches input method and Win never opens Start. The
/// session is held while the modifier is: releasing it stops, and a further
/// Space while it is held is the hands-free lock, as with a single key.
/// </remarks>
public sealed class HotkeyKeyboard
{
    /// <summary>The router's id for a combo, which is no single physical key.</summary>
    private const int ComboKeyId = -1;

    private readonly Func<PhysicalKey, bool> _isDown;

    /// <summary>Combo second keys whose press was swallowed: their repeats and release are ours too.</summary>
    private readonly HashSet<int> _swallowedTriggers = [];

    /// <summary>Creates the keyboard for <paramref name="key"/>.</summary>
    /// <param name="key">The dictation key.</param>
    /// <param name="isDown">Whether a key is physically down now (the hook asks the OS).</param>
    public HotkeyKeyboard(HotkeyKey key, Func<PhysicalKey, bool> isDown)
    {
        Router = new HotkeyRouter(key);
        _isDown = isDown;
    }

    /// <summary>The grammar and its routing.</summary>
    public HotkeyRouter Router { get; }

    /// <summary>The dictation key.</summary>
    public HotkeyKey Key => Router.Key;

    /// <summary>Changes the dictation key (see <see cref="HotkeyRouter.SetKey"/>).</summary>
    public HotkeyEffects SetKey(HotkeyKey key, TimeSpan now) => Router.SetKey(key, now);

    /// <summary>
    /// The hook was off and is back: feed a release the grammar missed (see
    /// <see cref="HotkeyRouter.Resync"/>).
    /// </summary>
    public HotkeyEffects Resync(TimeSpan now) => Router.Resync(IsBindingHeld(), now);

    /// <summary>Forgets keys that are no longer down (see <see cref="HotkeyRouter.ForgetReleasedKeys"/>).</summary>
    public void ForgetReleasedKeys(Func<int, bool> isPhysicallyDown, bool afterAbsence = false)
    {
        ArgumentNullException.ThrowIfNull(isPhysicallyDown);
        // A combo's swallowed second key is kept for the same reason the
        // router keeps its swallowed keys, and forgotten on the same terms.
        Router.ForgetReleasedKeys(isPhysicallyDown, afterAbsence);
        if (afterAbsence)
        {
            _swallowedTriggers.RemoveWhere(id => !isPhysicallyDown(id));
        }
    }

    /// <summary>A key-down that did not come from this app's own synthetic input.</summary>
    /// <param name="key">What the key is.</param>
    /// <param name="keyId">A stable id for the physical key (the virtual-key code).</param>
    /// <param name="now">Monotonic time.</param>
    public KeyboardDecision KeyDown(PhysicalKey key, int keyId, TimeSpan now)
    {
        if (Key.IsCombo() && IsTrigger(key))
        {
            if (_swallowedTriggers.Contains(keyId))
            {
                return new KeyboardDecision(true, HotkeyEffects.None); // the swallowed press's autorepeat
            }
            // A trigger already down before the modifier is the user's key, and
            // the hook reports its autorepeat as another down: only a fresh
            // press under the modifier starts the combo.
            if (!Router.KeyIsDown && !Router.IsTrackedDown(keyId) && IsModifierHeld() && !OtherModifiersDown(key))
            {
                _swallowedTriggers.Add(keyId);
                var begin = Router.KeyDown(new KeyStroke(KeyClass.Hotkey, ComboKeyId), now);
                return new KeyboardDecision(true, begin.Effects);
            }
        }
        var decision = Router.KeyDown(Stroke(key, keyId), now);
        return new KeyboardDecision(decision.Consume, decision.Effects);
    }

    /// <summary>A key-up that did not come from this app's own synthetic input.</summary>
    public KeyboardDecision KeyUp(PhysicalKey key, int keyId, TimeSpan now)
    {
        if (_swallowedTriggers.Remove(keyId))
        {
            return new KeyboardDecision(true, HotkeyEffects.None); // the app never saw the press
        }
        if (Key.IsCombo() && IsModifier(key) && Router.KeyIsDown && !IsModifierHeld(except: key))
        {
            Router.KeyUp(new KeyStroke(KeyClass.Modifier, keyId), now);
            var end = Router.KeyUp(new KeyStroke(KeyClass.Hotkey, ComboKeyId), now);
            var mask = Key.MasksMenuOnRelease();
            return new KeyboardDecision(mask, end.Effects, mask);
        }
        var wasHotkeyDown = Router.KeyIsDown;
        var stroke = Stroke(key, keyId);
        var decision = Router.KeyUp(stroke, now);
        if (wasHotkeyDown && stroke.Class == KeyClass.Hotkey && Key.MasksMenuOnRelease())
        {
            return new KeyboardDecision(true, decision.Effects, MaskMenu: true);
        }
        return new KeyboardDecision(decision.Consume, decision.Effects);
    }

    private KeyStroke Stroke(PhysicalKey key, int keyId)
    {
        if (!Key.IsCombo() && key == SingleKey(Key))
        {
            return new KeyStroke(KeyClass.Hotkey, keyId);
        }
        var keyClass = key switch
        {
            PhysicalKey.Space => KeyClass.Space,
            PhysicalKey.Escape => KeyClass.Escape,
            PhysicalKey.Other => KeyClass.Other,
            _ => KeyClass.Modifier,
        };
        return new KeyStroke(keyClass, keyId, keyClass == KeyClass.Space && OtherModifiersDown(key));
    }

    /// <summary>Whether the binding is physically held: its key, or a combo's modifier.</summary>
    private bool IsBindingHeld() => Key.IsCombo() ? IsModifierHeld() : _isDown(SingleKey(Key));

    private bool IsModifierHeld(PhysicalKey? except = null) =>
        ComboModifiers(Key).Any(modifier => modifier != except && _isDown(modifier));

    private bool IsModifier(PhysicalKey key) => ComboModifiers(Key).Contains(key);

    private bool IsTrigger(PhysicalKey key) => ComboTriggers(Key).Contains(key);

    /// <summary>
    /// Ctrl, Alt or Win held besides the binding's own keys and
    /// <paramref name="current"/>: Space with one of those is a chord, never the
    /// lock, and a combo with an extra modifier is someone else's shortcut.
    /// Shift is ignored; it has no system Space chord.
    /// </summary>
    private bool OtherModifiersDown(PhysicalKey current)
    {
        foreach (var modifier in ChordModifiers)
        {
            if (modifier != current && !IsBindingKey(modifier) && _isDown(modifier))
            {
                return true;
            }
        }
        return false;
    }

    private bool IsBindingKey(PhysicalKey key) =>
        Key.IsCombo() ? IsModifier(key) || IsTrigger(key) : key == SingleKey(Key);

    private static readonly PhysicalKey[] ChordModifiers =
    [
        PhysicalKey.LeftControl, PhysicalKey.RightControl,
        PhysicalKey.LeftAlt, PhysicalKey.RightAlt,
        PhysicalKey.LeftWin, PhysicalKey.RightWin,
    ];

    private static readonly PhysicalKey[] ControlKeys = [PhysicalKey.LeftControl, PhysicalKey.RightControl];
    private static readonly PhysicalKey[] AltKeys = [PhysicalKey.LeftAlt, PhysicalKey.RightAlt];
    private static readonly PhysicalKey[] WinKeys = [PhysicalKey.LeftWin, PhysicalKey.RightWin];
    private static readonly PhysicalKey[] SpaceKey = [PhysicalKey.Space];

    /// <summary>The physical key a one-key binding is.</summary>
    public static PhysicalKey SingleKey(HotkeyKey key) => key switch
    {
        HotkeyKey.RightControl => PhysicalKey.RightControl,
        HotkeyKey.RightAlt => PhysicalKey.RightAlt,
        HotkeyKey.LeftControl => PhysicalKey.LeftControl,
        HotkeyKey.LeftAlt => PhysicalKey.LeftAlt,
        _ => throw new ArgumentOutOfRangeException(nameof(key), key, "Not a one-key binding."),
    };

    private static PhysicalKey[] ComboModifiers(HotkeyKey key) => key switch
    {
        HotkeyKey.ControlWin or HotkeyKey.ControlSpace => ControlKeys,
        HotkeyKey.AltSpace => AltKeys,
        _ => [],
    };

    private static PhysicalKey[] ComboTriggers(HotkeyKey key) => key switch
    {
        HotkeyKey.ControlWin => WinKeys,
        HotkeyKey.ControlSpace or HotkeyKey.AltSpace => SpaceKey,
        _ => [],
    };
}
