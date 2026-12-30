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

namespace WhisperJot.Core.Hotkey;

/// <summary>An input to the hotkey grammar.</summary>
public enum HotkeyEvent
{
    /// <summary>The dictation key went down.</summary>
    HotkeyDown,
    /// <summary>The dictation key came up.</summary>
    HotkeyUp,
    /// <summary>Esc went down.</summary>
    EscDown,
    /// <summary>Any other key went down.</summary>
    OtherKeyDown,
    /// <summary>
    /// Space pressed while the dictation key is physically held: the hands-free
    /// gesture ("hold, tap Space, let go").
    /// </summary>
    SpaceLock,
    /// <summary>The double-tap window expired (fed back by the timer the caller armed).</summary>
    DoubleTapTimeout,
}

/// <summary>What the caller must do after an event.</summary>
/// <param name="Intent">The request for the session coordinator, if any.</param>
/// <param name="ArmTimer">Arm the double-tap timer to fire after this long.</param>
/// <param name="DisarmTimer">Cancel the double-tap timer.</param>
public readonly record struct HotkeyEffects(HotkeyIntent? Intent = null, TimeSpan? ArmTimer = null, bool DisarmTimer = false)
{
    /// <summary>Nothing to do.</summary>
    public static HotkeyEffects None => default;

    /// <summary>The press these effects belong to (see <see cref="HotkeyProcessor.Press"/>).</summary>
    public int Press { get; init; }

    /// <summary>
    /// Names the double-tap window that <see cref="ArmTimer"/> opens; pass these
    /// effects back to <see cref="HotkeyRouter.DoubleTapTimeout"/> when it fires.
    /// </summary>
    public int TimerId { get; init; }
}

/// <summary>Where the grammar is between key events.</summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1034:Nested types should not be visible",
    Justification = "A closed hierarchy (C#'s discriminated-union idiom, mirroring the Swift enum): HotkeyPhase.X reads as a case, and the cases' plain names would collide at namespace level.")]
public abstract record HotkeyPhase
{
    private HotkeyPhase()
    {
    }

    /// <summary>No press in progress.</summary>
    public sealed record Idle : HotkeyPhase;

    /// <summary>Key physically down; hold vs tap not yet decided.</summary>
    public sealed record Pressed(TimeSpan DownAt, TimeSpan SessionStartAt) : HotkeyPhase;

    /// <summary>A short tap was released; waiting for a possible second tap. Still recording.</summary>
    public sealed record PendingSecondTap(TimeSpan SessionStartAt) : HotkeyPhase;

    /// <summary>Hands-free.</summary>
    public sealed record Locked : HotkeyPhase;
}

/// <summary>
/// The pure hotkey grammar:
/// <list type="bullet">
/// <item>hold ≥ 0.3 s: push-to-talk, release finalizes</item>
/// <item>hold, tap Space: hands-free lock, press again finalizes</item>
/// <item>tap, tap (opt-in): hands-free lock</item>
/// <item>single tap: coaching hint, session quietly cancelled</item>
/// <item>Esc: cancel</item>
/// <item>another key within 1 s: accidental chord, silent abort</item>
/// </list>
/// Recording always starts on the first key-down (<see cref="HotkeyIntent.Begin"/>)
/// so no audio is lost while the grammar decides. Clock-free: callers pass
/// monotonic timestamps, and timers are returned as effects and fed back as
/// <see cref="HotkeyEvent.DoubleTapTimeout"/>. Not thread-safe; owned by the
/// hook's dispatch loop.
/// </summary>
public sealed class HotkeyProcessor
{
    /// <summary>
    /// When set, the next release of the hotkey belongs to a press that was
    /// already classified (lock stop, cancel, abort) and is swallowed.
    /// </summary>
    private bool _swallowNextUp;

    /// <summary>Where the grammar is now.</summary>
    public HotkeyPhase Phase { get; private set; } = new HotkeyPhase.Idle();

    /// <summary>
    /// When the open double-tap window closes. A second press at or after it is
    /// a new hold on the same recording, whenever the timer callback arrives:
    /// the timer is posted to the hook thread and can be late. Cleared when the
    /// lock is switched off or the binding changes during the window, since the
    /// press that follows was not meant as its second tap.
    /// </summary>
    private TimeSpan? _secondTapDeadline;

    /// <summary>
    /// When off, a short tap hints immediately and never arms the double-tap
    /// window. Off by default: firm taps routinely exceed the hold threshold and
    /// tap-tap was misread as hold-then-finalize. Space-while-holding replaced it.
    /// </summary>
    public bool DoubleTapLockEnabled
    {
        get;
        set
        {
            field = value;
            if (!value)
            {
                InvalidateTapWindow();
            }
        }
    }

    /// <summary>
    /// Counts double-tap windows. One press can open several (a late second
    /// press becomes a new hold, and its tap opens another), so the press alone
    /// cannot tell a retired timer from the live one.
    /// </summary>
    public int TimerId { get; private set; }

    /// <summary>The open double-tap window can no longer be completed by a second press.</summary>
    public void InvalidateTapWindow() => _secondTapDeadline = null;

    /// <summary>
    /// A Space sooner than this into the press is a chord, not the lock
    /// (<see cref="HotkeyKeyPolicy.SpaceLockMinimumHold"/>).
    /// </summary>
    public TimeSpan SpaceLockMinimumHold { get; set; } = TimeSpan.Zero;

    /// <summary>True while the hotkey is physically down (the Space-lock window).</summary>
    public bool IsKeyHeld => Phase is HotkeyPhase.Pressed;

    /// <summary>
    /// True while a session is in flight from the hotkey's point of view; the
    /// hook uses it to decide whether to claim Esc.
    /// </summary>
    public bool IsSessionActive => Phase is not HotkeyPhase.Idle;

    /// <summary>
    /// Counts presses that start a session (an idle key-down). The grammar runs
    /// on the hook thread and the coordinator on the owner, speaking by posted
    /// messages, so a reset or a session-ended notice can arrive after the user
    /// has pressed again; each one names the press it is about, and one about
    /// an earlier press is ignored. Otherwise a late reset lands on the live
    /// press and leaves a recording that only Esc ends.
    /// </summary>
    public int Press { get; private set; }

    /// <summary>
    /// Snap back to idle after the coordinator refuses <paramref name="press"/>'s
    /// begin (secure field, busy). Otherwise a Space-lock on the phantom session
    /// strands the grammar in <see cref="HotkeyPhase.Locked"/> and eats the next
    /// dictation. Ignored when it is not the current press.
    /// </summary>
    public void Reset(int press)
    {
        if (press != Press)
        {
            return;
        }
        Phase = new HotkeyPhase.Idle();
        _swallowNextUp = false;
    }

    /// <summary>
    /// The coordinator ended <paramref name="press"/>'s session by other means
    /// (pill stop, recording cap, engine death, disk failure, sleep). A grammar
    /// left locked would keep claiming Esc system-wide and read the next press
    /// as a stop, so drop whatever it holds. A key still down goes inert: its
    /// session is over, so its release does nothing and a Space tapped meanwhile
    /// is just a Space, not a lock on no session that eats the next press. A
    /// notice about an earlier press changes nothing.
    /// </summary>
    public HotkeyEffects SessionEnded(int press)
    {
        var none = new HotkeyEffects { Press = Press };
        if (press != Press)
        {
            return none;
        }
        switch (Phase)
        {
            case HotkeyPhase.Pressed:
                Phase = new HotkeyPhase.Idle();
                _swallowNextUp = true;
                return none;
            case HotkeyPhase.PendingSecondTap:
                Phase = new HotkeyPhase.Idle();
                _swallowNextUp = false;
                return none with { DisarmTimer = true };
            case HotkeyPhase.Locked:
                // A Space-lock whose key is still down: its release lands on Idle
                // and is inert there, which is exactly right.
                Phase = new HotkeyPhase.Idle();
                _swallowNextUp = false;
                return none;
            default:
                return none;
        }
    }

    /// <summary>Feeds one event at monotonic time <paramref name="now"/>.</summary>
    public HotkeyEffects Handle(HotkeyEvent @event, TimeSpan now) => (Phase switch
    {
        HotkeyPhase.Idle => HandleIdle(@event, now),
        HotkeyPhase.Pressed pressed => HandlePressed(pressed, @event, now),
        HotkeyPhase.PendingSecondTap pending => HandlePendingSecondTap(pending, @event, now),
        HotkeyPhase.Locked => HandleLocked(@event),
        _ => throw new InvalidOperationException($"Unknown hotkey phase {Phase}."),
    }) with { Press = Press };

    private HotkeyEffects HandleIdle(HotkeyEvent @event, TimeSpan now)
    {
        switch (@event)
        {
            case HotkeyEvent.HotkeyDown:
                Press++;
                Phase = new HotkeyPhase.Pressed(DownAt: now, SessionStartAt: now);
                _swallowNextUp = false;
                return new HotkeyEffects(HotkeyIntent.Begin);
            case HotkeyEvent.HotkeyUp:
                // Residual release of a press already classified (lock stop, cancel…).
                _swallowNextUp = false;
                return HotkeyEffects.None;
            default:
                return HotkeyEffects.None;
        }
    }

    private HotkeyEffects HandlePressed(HotkeyPhase.Pressed pressed, HotkeyEvent @event, TimeSpan now)
    {
        switch (@event)
        {
            case HotkeyEvent.HotkeyUp:
                if (_swallowNextUp)
                {
                    _swallowNextUp = false;
                    return HotkeyEffects.None;
                }
                if (now - pressed.DownAt >= HotkeyTuning.HoldThreshold)
                {
                    Phase = new HotkeyPhase.Idle();
                    return new HotkeyEffects(HotkeyIntent.Finalize);
                }
                if (DoubleTapLockEnabled)
                {
                    Phase = new HotkeyPhase.PendingSecondTap(pressed.SessionStartAt);
                    _secondTapDeadline = now + HotkeyTuning.DoubleTapWindow;
                    TimerId++;
                    return new HotkeyEffects(ArmTimer: HotkeyTuning.DoubleTapWindow) { TimerId = TimerId };
                }
                Phase = new HotkeyPhase.Idle();
                return new HotkeyEffects(HotkeyIntent.ShortTapHint);

            case HotkeyEvent.EscDown:
                Phase = new HotkeyPhase.Idle();
                _swallowNextUp = true;
                return new HotkeyEffects(HotkeyIntent.Cancel);

            case HotkeyEvent.OtherKeyDown:
                if (now - pressed.SessionStartAt < HotkeyTuning.InterruptionWindow)
                {
                    Phase = new HotkeyPhase.Idle();
                    _swallowNextUp = true;
                    return new HotkeyEffects(HotkeyIntent.AbortAccidental);
                }
                // After the window the user is deliberately chording mid-hold: keep going.
                return HotkeyEffects.None;

            case HotkeyEvent.SpaceLock when now - pressed.DownAt < SpaceLockMinimumHold:
                // A modifier hotkey plus a quick Space is a system chord the user
                // meant; the caller passes the Space through, and here it is just
                // another key.
                return HandlePressed(pressed, HotkeyEvent.OtherKeyDown, now);

            case HotkeyEvent.SpaceLock:
                // Hold plus Space is hands-free, with no timing window. The
                // release that follows belongs to this gesture and must not finalize.
                Phase = new HotkeyPhase.Locked();
                _swallowNextUp = true;
                return new HotkeyEffects(HotkeyIntent.LockIn);

            default:
                return HotkeyEffects.None;
        }
    }

    private HotkeyEffects HandlePendingSecondTap(HotkeyPhase.PendingSecondTap pending, HotkeyEvent @event, TimeSpan now)
    {
        switch (@event)
        {
            case HotkeyEvent.HotkeyDown when _secondTapDeadline is not { } deadline || now >= deadline:
                // Expired or invalidated, and its timeout not yet delivered.
                // Capture is still running, so classify a fresh hold on the
                // same recording without a second Begin.
                Phase = new HotkeyPhase.Pressed(DownAt: now, SessionStartAt: now);
                return new HotkeyEffects(DisarmTimer: true);

            case HotkeyEvent.HotkeyDown:
                Phase = new HotkeyPhase.Locked();
                _swallowNextUp = true;
                return new HotkeyEffects(HotkeyIntent.LockIn, DisarmTimer: true);

            case HotkeyEvent.DoubleTapTimeout:
                Phase = new HotkeyPhase.Idle();
                return new HotkeyEffects(HotkeyIntent.ShortTapHint);

            case HotkeyEvent.EscDown:
                Phase = new HotkeyPhase.Idle();
                return new HotkeyEffects(HotkeyIntent.Cancel, DisarmTimer: true);

            case HotkeyEvent.OtherKeyDown:
                Phase = new HotkeyPhase.Idle();
                var intent = now - pending.SessionStartAt < HotkeyTuning.InterruptionWindow
                    ? HotkeyIntent.AbortAccidental
                    : HotkeyIntent.Cancel;
                return new HotkeyEffects(intent, DisarmTimer: true);

            case HotkeyEvent.HotkeyUp:
                _swallowNextUp = false;
                return HotkeyEffects.None;

            default:
                // SpaceLock: the key is not held, so Space types normally.
                return HotkeyEffects.None;
        }
    }

    private HotkeyEffects HandleLocked(HotkeyEvent @event)
    {
        switch (@event)
        {
            case HotkeyEvent.HotkeyDown:
                Phase = new HotkeyPhase.Idle();
                _swallowNextUp = true;
                return new HotkeyEffects(HotkeyIntent.Finalize);

            case HotkeyEvent.EscDown:
                Phase = new HotkeyPhase.Idle();
                return new HotkeyEffects(HotkeyIntent.Cancel);

            case HotkeyEvent.HotkeyUp:
                _swallowNextUp = false;
                return HotkeyEffects.None;

            default:
                // Typing, stale timers and Space are all fine while hands-free.
                return HotkeyEffects.None;
        }
    }
}
