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

using System.Globalization;
using System.Text;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Tests.Session;

namespace WhisperJot.Core.Tests.Hotkey;

public sealed class HotkeyVerificationTests
{
    private sealed class Keyboard(HotkeyKey key)
    {
        internal HotkeyRouter Router { get; } = new(key);
        internal TimeSpan Now { get; set; }
        private bool _external;
        private HotkeyEffects _timer;

        internal RouteDecision Input(char action)
        {
            switch (action)
            {
                case 'd': return Router.KeyDown(new KeyStroke(KeyClass.Hotkey, 1), Now);
                case 'u': return Router.KeyUp(new KeyStroke(KeyClass.Hotkey, 1), Now);
                case 's' or 'c': return Router.KeyDown(new KeyStroke(KeyClass.Space, 2, action == 'c'), Now);
                case 'S': return Router.KeyUp(new KeyStroke(KeyClass.Space, 2), Now);
                case 'e': return Router.KeyDown(new KeyStroke(KeyClass.Escape, 3), Now);
                case 'E': return Router.KeyUp(new KeyStroke(KeyClass.Escape, 3), Now);
                case 'a': return Router.KeyDown(new KeyStroke(KeyClass.Other, 4), Now);
                case 'A': return Router.KeyUp(new KeyStroke(KeyClass.Other, 4), Now);
                case 't': Router.DoubleTapLockEnabled = !Router.DoubleTapLockEnabled; break;
                case 'x':
                    _external = !_external;
                    Router.UpdateSession(new HotkeySession(_external ? -1 : null, null));
                    break;
                case 'z' or 'Z':
                    return new(false, Router.Processor.SessionEnded(Router.Processor.Press - (action == 'Z' ? 1 : 0)));
                case 'r' or 'R': Router.ResetGrammar(Router.Processor.Press - (action == 'R' ? 1 : 0)); break;
                case 'f': return new(false, Router.SetKey(Router.Key, Now));
                case 'g': return new(false, Router.Resync(false, Now));
                case 'h': Now += TimeSpan.FromMilliseconds(500); break;
                case 'l': Now += TimeSpan.FromMilliseconds(1250); break;
                case 'w':
                    Now += TimeSpan.FromMilliseconds(500);
                    return new(false, Router.DoubleTapTimeout(_timer, Now));
                default: throw new InvalidDataException($"Unknown input {action}");
            }
            return RouteDecision.Pass;
        }

        internal void Observe(char action, StringBuilder output)
        {
            var step = Input(action);
            var effects = step.Effects;
            if (effects.ArmTimer.HasValue)
            {
                _timer = effects;
            }
            var intent = effects.Intent switch
            {
                HotkeyIntent.Begin => 'B',
                HotkeyIntent.Cancel => effects.Press == -1 ? 'X' : 'C',
                HotkeyIntent.AbortAccidental => 'A',
                HotkeyIntent.ShortTapHint => 'T',
                HotkeyIntent.Finalize => 'F',
                HotkeyIntent.LockIn => 'L',
                null => '-',
                _ => throw new InvalidOperationException(),
            };
            var phase = Router.Processor.Phase switch
            {
                HotkeyPhase.Idle => 'I',
                HotkeyPhase.Pressed => 'D',
                HotkeyPhase.PendingSecondTap => 'P',
                HotkeyPhase.Locked => 'K',
                _ => throw new InvalidOperationException(),
            };
            if (effects.Intent.HasValue && intent != 'X')
            {
                Assert.Equal(Router.Processor.Press, effects.Press);
            }
            if (effects.ArmTimer is { } delay)
            {
                Assert.Equal(TimeSpan.FromMilliseconds(500), delay);
                Assert.False(effects.DisarmTimer);
            }
            output.Append(intent).Append(step.Consume ? '+' : '-')
                .Append(effects.ArmTimer.HasValue ? '+' : effects.DisarmTimer ? 'D' : '-')
                .Append(phase).Append(Router.KeyIsDown ? '1' : '0')
                .Append(Router.Processor.Press.ToString(CultureInfo.InvariantCulture));
        }
    }

    [Fact(Explicit = true)]
    public void Every_router_transition()
    {
        var path = Environment.GetEnvironmentVariable("JOT_HOTKEY_CASES");
        Assert.NotNull(path);
        var count = 0;
        foreach (var line in File.ReadLines(path))
        {
            var fields = line.Split(' ');
            Assert.Equal(3, fields.Length);
            // Windows retains the modifier in the system key state. Only
            // the Mac consumes a changing edge of the binding itself.
            var expected = fields[2].Replace('m', '-');
            foreach (var key in HotkeyKeyPolicy.All.Where(key => key.IsCombo() == (fields[0] == "F")))
            {
                var keyboard = new Keyboard(key);
                var actual = new StringBuilder(expected.Length);
                foreach (var action in fields[1])
                {
                    keyboard.Observe(action, actual);
                }
                Assert.True(actual.Equals(expected.AsSpan()), $"{key} {fields[1]} expected {expected}, got {actual}");
                count++;
            }
        }
        Assert.Equal(71_050, count);
    }

    [Fact]
    public void Every_order_of_a_combo_and_an_extra_modifier_respects_the_trigger_edge()
    {
        PhysicalKey[] control = [PhysicalKey.LeftControl, PhysicalKey.RightControl];
        PhysicalKey[] alt = [PhysicalKey.LeftAlt, PhysicalKey.RightAlt];
        PhysicalKey[] win = [PhysicalKey.LeftWin, PhysicalKey.RightWin];
        PhysicalKey[] space = [PhysicalKey.Space];
        var count = 0;
        foreach (var binding in new[] { HotkeyKey.ControlSpace, HotkeyKey.AltSpace, HotkeyKey.ControlWin })
        {
            var combinations = from modifier in binding == HotkeyKey.AltSpace ? alt : control
                               from extra in binding == HotkeyKey.AltSpace ? control : alt
                               from trigger in binding == HotkeyKey.ControlWin ? win : space
                               select new[] { modifier, extra, trigger };
            foreach (var keys in combinations)
            {
                foreach (var order in ComboOrders())
                {
                    CheckCombo(binding, keys, order);
                    count++;
                }
            }
        }
        Assert.Equal(1440, count);
    }

    private static IEnumerable<int[]> ComboOrders()
    {
        // Each physical key occurs twice. Its first occurrence is down and
        // its second is up. This leaves 6! / 2^3 distinct orders.
        for (var code = 0; code < 729; code++)
        {
            var order = new int[6];
            var rest = code;
            for (var i = 0; i < order.Length; i++)
            {
                order[i] = rest % 3;
                rest /= 3;
            }
            if (order.Count(k => k == 0) == 2 && order.Count(k => k == 1) == 2)
            {
                yield return order;
            }
        }
    }

    private static void CheckCombo(HotkeyKey binding, PhysicalKey[] keys, int[] order)
    {
        var held = new HashSet<PhysicalKey>();
        var keyboard = new HotkeyKeyboard(binding, held.Contains);
        var active = false;
        var claimed = false;
        var now = TimeSpan.Zero;
        foreach (var index in order)
        {
            var key = keys[index];
            var up = held.Contains(key);
            var step = up ? keyboard.KeyUp(key, (int)key, now) : keyboard.KeyDown(key, (int)key, now);
            var start = index == 2 && !up && held.Contains(keys[0]) && !held.Contains(keys[1]);
            var stop = index == 0 && up && active;
            var mask = stop && binding == HotkeyKey.AltSpace;
            claimed |= start;
            active = (active || start) && !stop;
            HotkeyIntent? expected = start ? HotkeyIntent.Begin : stop ? HotkeyIntent.Finalize : null;
            Assert.True(step.Effects.Intent == expected && step.MaskMenu == mask
                && step.Consume == (mask || (index == 2 && claimed)) && keyboard.Router.Processor.IsSessionActive == active,
                $"{binding}, order {string.Join(',', order)}, {key} at {now}, got {step}");
            if (up)
            {
                held.Remove(key);
            }
            else
            {
                held.Add(key);
            }
            now += TimeSpan.FromSeconds(1);
        }
        Assert.False(active);
    }

    [Fact]
    public void Hold_and_chord_boundaries()
    {
        foreach (var key in HotkeyKeyPolicy.All)
        {
            foreach (var ms in new[] { 0, 299, 300, 301, 999, 1000, 1001 })
            {
                RouteDecision AfterDown(char action)
                {
                    var keyboard = new Keyboard(key);
                    keyboard.Input('d');
                    keyboard.Now = TimeSpan.FromMilliseconds(ms);
                    return keyboard.Input(action);
                }
                Assert.Equal(ms < 300 ? HotkeyIntent.ShortTapHint : HotkeyIntent.Finalize, AfterDown('u').Effects.Intent);
                var space = AfterDown('s');
                var locks = key.IsCombo() || ms >= 300;
                Assert.Equal(locks, space.Consume);
                Assert.Equal(locks ? HotkeyIntent.LockIn : HotkeyIntent.AbortAccidental, space.Effects.Intent);
                var chord = AfterDown('c');
                Assert.False(chord.Consume);
                Assert.Equal(ms < 1000 ? HotkeyIntent.AbortAccidental : null, chord.Effects.Intent);
            }
        }
    }

    [Fact]
    public void Reinstall_after_a_missing_modifier_release_keeps_ownership_of_held_gestures()
    {
        var violations = new List<string>();
        foreach (var binding in HotkeyKeyPolicy.All.Where(key => !key.IsCombo()))
        {
            foreach (var gesture in new[] { PhysicalKey.Space, PhysicalKey.Escape })
            {
                var modifier = HotkeyKeyboard.SingleKey(binding);
                var held = new HashSet<PhysicalKey>();
                var keyboard = new HotkeyKeyboard(binding, held.Contains);
                keyboard.KeyDown(modifier, (int)modifier, TimeSpan.Zero);
                held.Add(modifier);
                var first = keyboard.KeyDown(gesture, (int)gesture, TimeSpan.FromSeconds(1));
                Assert.True(first.Consume);
                // The system never saw the swallowed down. Only the binding's
                // release happens in the gap, while the gesture is still held.
                held.Clear();
                keyboard.ForgetReleasedKeys(_ => false);
                keyboard.Resync(TimeSpan.FromSeconds(2));
                var repeat = keyboard.KeyDown(gesture, (int)gesture, TimeSpan.FromSeconds(3));
                var up = keyboard.KeyUp(gesture, (int)gesture, TimeSpan.FromSeconds(4));
                if (!repeat.Consume || !up.Consume || repeat.Effects.Intent.HasValue || up.Effects.Intent.HasValue)
                {
                    violations.Add($"{binding} + {gesture}, swallowed repeat={repeat.Consume}, release={up.Consume}");
                }
            }
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }

    [Fact]
    public void Late_timer_cannot_extend_the_double_tap_window()
    {
        var violations = new List<string>();
        foreach (var key in HotkeyKeyPolicy.All)
        {
            using var h = new CoordinatorHarness();
            var keyboard = new Keyboard(key);
            keyboard.Router.DoubleTapLockEnabled = true;
            HotkeyEffects Deliver(char action, int ms)
            {
                var now = TimeSpan.FromMilliseconds(ms);
                h.Elapse(now - keyboard.Now);
                keyboard.Now = now;
                var effects = keyboard.Input(action).Effects;
                if (effects.Intent is { } intent)
                {
                    h.Handle(intent, effects.Press);
                    h.Pump();
                }
                return effects;
            }
            Deliver('d', 0);
            Assert.True(h.Capture.Started);
            Assert.Equal(TimeSpan.FromMilliseconds(500), Deliver('u', 125).ArmTimer);
            var second = Deliver('d', 750);
            // Disarming the existing timer suppresses the delayed callback.
            if (!second.DisarmTimer)
            {
                Deliver('w', 750);
            }
            Deliver('u', 1500);
            if (second.Intent == HotkeyIntent.LockIn || keyboard.Router.Processor.IsSessionActive ||
                h.State is DictationState.Recording { Locked: true })
            {
                violations.Add($"{key} after a 625 ms gap and both releases, state={h.State}");
            }
            h.Handle(HotkeyIntent.Cancel);
            h.Settle();
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }

    // LowLevelKeyboardProc and About Keyboard Input (Microsoft Learn, checked
    // 2026-12-26). Model another down before release, with the modifier now held.
    [Fact]
    public void Repeating_a_previously_passed_space_cannot_start_a_recording()
    {
        var violations = new List<string>();
        foreach (var modifier in new[] { PhysicalKey.LeftControl, PhysicalKey.RightControl, PhysicalKey.LeftAlt, PhysicalKey.RightAlt })
        {
            var key = modifier is PhysicalKey.LeftAlt or PhysicalKey.RightAlt ? HotkeyKey.AltSpace : HotkeyKey.ControlSpace;
            var held = new HashSet<PhysicalKey>();
            var keyboard = new HotkeyKeyboard(key, held.Contains);
            using var h = new CoordinatorHarness();
            KeyboardDecision Down(PhysicalKey physical, int ms)
            {
                var step = keyboard.KeyDown(physical, (int)physical, TimeSpan.FromMilliseconds(ms));
                held.Add(physical);
                if (step.Effects.Intent is { } intent)
                {
                    h.Handle(intent, step.Effects.Press);
                    h.Pump();
                }
                return step;
            }
            Assert.False(Down(PhysicalKey.Space, 0).Consume);
            Assert.Null(Down(modifier, 200).Effects.Intent);
            Assert.False(h.Capture.Started);
            var repeat = Down(PhysicalKey.Space, 700);
            var release = keyboard.KeyUp(PhysicalKey.Space, (int)PhysicalKey.Space, TimeSpan.FromMilliseconds(750));
            if (repeat.Consume || release.Consume || repeat.Effects.Intent.HasValue || h.Capture.Started)
            {
                violations.Add($"{modifier}: repeat={repeat.Effects.Intent}, mic started={h.Capture.Started}, release consumed={release.Consume}");
            }
            if (h.Capture.Started)
            {
                h.Handle(HotkeyIntent.Cancel);
                h.Settle();
            }
        }
        Assert.True(violations.Count == 0, string.Join(Environment.NewLine, violations));
    }
}
