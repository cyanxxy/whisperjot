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

/// <summary>How the keyboard hook classifies a physical key before routing it.</summary>
public enum KeyClass
{
    /// <summary>The configured dictation key.</summary>
    Hotkey,
    /// <summary>Space.</summary>
    Space,
    /// <summary>Esc.</summary>
    Escape,
    /// <summary>Any other modifier (Shift, the other Ctrl, Alt, Win): never a gesture and never a typed key.</summary>
    Modifier,
    /// <summary>Everything else.</summary>
    Other,
}

/// <summary>One physical key event, as the hook saw it.</summary>
/// <param name="Class">What the key is to the grammar.</param>
/// <param name="KeyId">A stable id for the physical key (the virtual-key code), for repeat and release tracking.</param>
/// <param name="OtherModifiersDown">
/// Ctrl, Alt or Win is down other than the dictation key itself: Space with
/// one of those is a chord, never the lock. Shift is ignored; it has no system
/// Space chord.
/// </param>
public readonly record struct KeyStroke(KeyClass Class, int KeyId, bool OtherModifiersDown = false);

/// <summary>What the hook must do with one event.</summary>
/// <param name="Consume">True: the event never reaches any app.</param>
/// <param name="Effects">What to tell the coordinator and the timer.</param>
public readonly record struct RouteDecision(bool Consume, HotkeyEffects Effects)
{
    /// <summary>Let the event through untouched.</summary>
    public static RouteDecision Pass => default;
}

/// <summary>
/// Decides, per key event, whether the hook swallows it and what it means to
/// the grammar. Pure apart from its own state, so the hook stays a thin shell.
/// The hook thread owns the grammar. Only UpdateSession runs on the owner thread.
/// </summary>
/// <remarks>
/// Unlike the macOS router, the dictation key itself always passes through.
/// Windows tracks modifier state from the events it sees, so swallowing Right
/// Ctrl would turn the user's Right-Ctrl+C into a plain "c" typed into their
/// document. Passing it costs nothing: the chord aborts the young session (the
/// accidental-chord rule), and the shortcut works as the user meant.
/// </remarks>
public sealed class HotkeyRouter
{
    /// <summary>Keys whose initial press was swallowed (Esc, a locking Space): their repeats and release are ours too.</summary>
    private readonly HashSet<int> _swallowed = [];

    /// <summary>Keys physically down, to tell a fresh press from an autorepeat (the hook reports both as key-down).</summary>
    private readonly HashSet<int> _down = [];

    /// <summary>Creates a router for <paramref name="key"/>.</summary>
    public HotkeyRouter(HotkeyKey key = HotkeyKeyPolicy.Default)
    {
        Key = key;
        Processor.SpaceLockMinimumHold = key.SpaceLockMinimumHold();
    }

    /// <summary>The dictation key.</summary>
    public HotkeyKey Key { get; private set; }

    /// <summary>The grammar.</summary>
    public HotkeyProcessor Processor { get; } = new();

    private int? _bindingDown;

    /// <summary>Edge detector for the dictation key.</summary>
    public bool KeyIsDown => _bindingDown.HasValue;

    private volatile HotkeySession _session = new(null, null);

    /// <summary>Owner thread. Publish without waiting for the hook's message pump.</summary>
    public void UpdateSession(HotkeySession session) => _session = session;

    /// <summary>The opt-in double-tap lock.</summary>
    public bool DoubleTapLockEnabled
    {
        get => Processor.DoubleTapLockEnabled;
        set => Processor.DoubleTapLockEnabled = value;
    }

    /// <summary>
    /// Changes the dictation key. A press of the old key in progress is ended
    /// as if released now, because its release will never match the new key: a
    /// hold finalizes (the words are kept), a tap is a tap.
    /// </summary>
    public HotkeyEffects SetKey(HotkeyKey newKey, TimeSpan now)
    {
        // Same key: keep the edge detector, or a settings write re-applying the
        // config mid-hold would swallow the coming release and strand the session.
        if (newKey == Key)
        {
            return HotkeyEffects.None;
        }
        var wasDown = KeyIsDown;
        Key = newKey;
        Processor.SpaceLockMinimumHold = newKey.SpaceLockMinimumHold();
        _bindingDown = null;
        var effects = wasDown || Processor.IsKeyHeld ? Processor.Handle(HotkeyEvent.HotkeyUp, now) : HotkeyEffects.None;
        // Neither a tap of the old binding nor this synthetic release can be
        // the first tap of a double tap on the new one.
        Processor.InvalidateTapWindow();
        return effects;
    }

    /// <summary>The coordinator refused <paramref name="press"/>'s begin: the grammar's session is phantom.</summary>
    public void ResetGrammar(int press) => Processor.Reset(press);

    /// <summary>
    /// The hook was off (Windows removes a hook that answers too slowly, silently)
    /// and has just been reinstalled: events from the gap are gone. If the
    /// release was among them the grammar still thinks the key is held, so
    /// recording would run forever. Feed the missing release. A press missed in
    /// the gap is not synthesized: starting a recording on a guess is worse than
    /// waiting for the next real press.
    /// </summary>
    public HotkeyEffects Resync(bool keyPhysicallyDown, TimeSpan now)
    {
        if (!(KeyIsDown || Processor.IsKeyHeld) || keyPhysicallyDown)
        {
            return HotkeyEffects.None;
        }
        // ForgetReleasedKeys already checked the other keys individually
        // (GetAsyncKeyState, Microsoft Learn, 2026-12-30). A held key's next
        // repeat must keep the original pass or swallow decision.
        if (_bindingDown is int id)
        {
            _down.Remove(id);
            _bindingDown = null;
        }
        return Processor.Handle(HotkeyEvent.HotkeyUp, now);
    }

    /// <summary>Whether the router has seen <paramref name="keyId"/> go down and not yet up.</summary>
    public bool IsTrackedDown(int keyId) => _down.Contains(keyId);

    /// <summary>
    /// Forgets keys that are no longer down. A release lost while the hook was
    /// off would otherwise leave the key marked down, and its next real press
    /// would be read as an autorepeat (a Space-lock silently ignored).
    /// </summary>
    /// <remarks>
    /// Keys the hook swallowed are kept unless <paramref name="afterAbsence"/>:
    /// a swallowed event never reaches the system's key state, so a Space held
    /// down right now reads as released, and forgetting it made its next
    /// autorepeat a fresh press that locked hands-free. After the user was
    /// away (an unlock, a resume) nothing is still held, and a release lost on
    /// the secure desktop would otherwise eat that key's next press as its echo.
    /// </remarks>
    public void ForgetReleasedKeys(Func<int, bool> isPhysicallyDown, bool afterAbsence = false)
    {
        ArgumentNullException.ThrowIfNull(isPhysicallyDown);
        if (afterAbsence)
        {
            _swallowed.RemoveWhere(key => !isPhysicallyDown(key));
        }
        _down.RemoveWhere(key => !_swallowed.Contains(key) && !isPhysicallyDown(key));
    }

    /// <summary>
    /// The double-tap timer armed by <paramref name="armedBy"/> fired. A timer
    /// from an earlier press or an earlier window of this press changes
    /// nothing: the hook posts the callback, and a disarm can come too late
    /// to stop it.
    /// </summary>
    public HotkeyEffects DoubleTapTimeout(HotkeyEffects armedBy, TimeSpan now)
    {
        if (armedBy.Press != Processor.Press || armedBy.TimerId != Processor.TimerId)
        {
            return HotkeyEffects.None;
        }
        RetireEndedPress(_session);
        return Processor.Handle(HotkeyEvent.DoubleTapTimeout, now);
    }

    /// <summary>A key-down that did not come from this app's own synthetic input.</summary>
    public RouteDecision KeyDown(KeyStroke stroke, TimeSpan now)
    {
        var session = _session;
        RetireEndedPress(session);
        var isAutorepeat = !_down.Add(stroke.KeyId);
        if (stroke.Class == KeyClass.Hotkey)
        {
            if (KeyIsDown)
            {
                return RouteDecision.Pass; // the key's own autorepeat
            }
            _bindingDown = stroke.KeyId;
            return new RouteDecision(Consume: false, Processor.Handle(HotkeyEvent.HotkeyDown, now));
        }
        // Autorepeats are echoes, not intent: a key held from before the session
        // must not abort it, and a held Space or Esc must not re-fire a gesture.
        // But the echo of a press we swallowed is swallowed too, or an Esc held a
        // beat too long drops vim out of insert mode.
        if (isAutorepeat)
        {
            return _swallowed.Contains(stroke.KeyId) ? new RouteDecision(true, HotkeyEffects.None) : RouteDecision.Pass;
        }
        // A fresh press starts over: a stale entry (its release lost while the
        // hook was off) must not outlive the next real press of that key.
        _swallowed.Remove(stroke.KeyId);
        var decision = Classify(stroke, now, session.CancelPress);
        if (decision.Consume)
        {
            _swallowed.Add(stroke.KeyId);
        }
        return decision;
    }

    /// <summary>
    /// A key-up. Swallowed only when its press was: the app never saw that
    /// press, so it must not see the release either.
    /// </summary>
    public RouteDecision KeyUp(KeyStroke stroke, TimeSpan now)
    {
        _down.Remove(stroke.KeyId);
        if (stroke.Class == KeyClass.Hotkey)
        {
            if (!KeyIsDown)
            {
                return RouteDecision.Pass;
            }
            _bindingDown = null;
            RetireEndedPress(_session);
            return new RouteDecision(Consume: false, Processor.Handle(HotkeyEvent.HotkeyUp, now));
        }
        return _swallowed.Remove(stroke.KeyId) ? new RouteDecision(true, HotkeyEffects.None) : RouteDecision.Pass;
    }

    /// <summary>
    /// Drops a press whose recording already ended (cap, unplugged mic, pill
    /// stop), so letting go of a key still held says nothing about it (see
    /// <see cref="HotkeyProcessor.SessionEnded"/>).
    /// </summary>
    private void RetireEndedPress(HotkeySession session)
    {
        if (session.EndedPress is int ended)
        {
            Processor.SessionEnded(ended);
        }
    }

    private RouteDecision Classify(KeyStroke stroke, TimeSpan now, int? cancelPress)
    {
        // Space while the dictation key is held is the hands-free lock, unless
        // another modifier is down (a chord) or the key went down only just now
        // (Ctrl+Space and friends: the grammar reads that as an accidental chord).
        // Either way that Space is the user's; only a Space that locked is consumed.
        if (stroke.Class == KeyClass.Space && Processor.IsKeyHeld && !stroke.OtherModifiersDown)
        {
            var effects = Processor.Handle(HotkeyEvent.SpaceLock, now);
            return new RouteDecision(effects.Intent == HotkeyIntent.LockIn, effects);
        }
        // Esc cancels grammar sessions and externally tracked ones alike.
        if (stroke.Class == KeyClass.Escape && cancelPress.HasValue && !Processor.IsSessionActive)
        {
            return new RouteDecision(true, new HotkeyEffects(HotkeyIntent.Cancel) { Press = cancelPress.Value });
        }
        if (!Processor.IsSessionActive || stroke.Class == KeyClass.Modifier)
        {
            return RouteDecision.Pass;
        }
        if (stroke.Class == KeyClass.Escape)
        {
            return new RouteDecision(true, Processor.Handle(HotkeyEvent.EscDown, now)); // Esc is ours only while dictating
        }
        return new RouteDecision(false, Processor.Handle(HotkeyEvent.OtherKeyDown, now)); // typing passes through
    }
}
