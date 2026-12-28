import Session

/- HotkeyProcessor after the router has classified a physical edge.
   Monotonic time is in milliseconds. An invalidated pending window
   still owns its timeout, but cannot lock on another down edge. -/
namespace Gesture

inductive Phase where
  | idle | pressed (since : Nat) | pending (deadline : Option Nat) | locked
  deriving DecidableEq

structure State where
  phase : Phase := .idle
  press : Nat := 0
  timer : Nat := 0
  deriving DecidableEq

inductive Intent where
  | begin | lockIn | finalize | cancel | abortAccidental | shortTapHint
  deriving DecidableEq

inductive Input where
  | hotkeyDown | hotkeyUp | otherKeyDown | spaceLock | escDown
  | timeout (press timer : Nat) | ended (press : Nat) | refused (press : Nat)
  | invalidate
  deriving DecidableEq

structure Output where
  state : State
  intent : Option Intent := none
  arm : Bool := false
  disarm : Bool := false

def pending : Phase → Bool
  | .pending _ => true
  | _ => false

def held : Phase → Bool
  | .pressed _ => true
  | _ => false

def step (s : State) (doubleTap : Bool) (delay now : Nat) (e : Input) : Output :=
  let idle := {s with phase := .idle}
  let stop := fun i => {state := idle, intent := some i, disarm := pending s.phase : Output}
  let stay : Output := {state := s}
  match s.phase, e with
  | _, .ended p => if p = s.press then {state := idle, disarm := pending s.phase} else stay
  | _, .refused p => if p = s.press then {state := idle} else stay
  | .idle, .hotkeyDown =>
    {state := {s with phase := .pressed now, press := s.press + 1}, intent := some .begin}
  | .idle, _ => stay
  | _, .escDown => stop .cancel
  | .pressed atDown, .hotkeyUp =>
    if atDown + 300 ≤ now then stop .finalize
    else if doubleTap then {state := {s with phase := .pending (some (now + 500)), timer := s.timer + 1}, arm := true}
    else stop .shortTapHint
  | .pressed atDown, .spaceLock =>
    if atDown + delay ≤ now then {state := {s with phase := .locked}, intent := some .lockIn}
    else if now < atDown + 1000 then stop .abortAccidental else stay
  | .pressed atDown, .otherKeyDown => if now < atDown + 1000 then stop .abortAccidental else stay
  | .pending due, .hotkeyDown =>
    if due.any (now < ·) then
      {state := {s with phase := .locked}, intent := some .lockIn, disarm := true}
    else {state := {s with phase := .pressed now}, disarm := true}
  | .pending _, .timeout p t =>
    if p = s.press ∧ t = s.timer then {state := idle, intent := some .shortTapHint} else stay
  | .pending _, .invalidate => {state := {s with phase := .pending none}}
  | .pending _, .otherKeyDown => stop .abortAccidental
  | .locked, .hotkeyDown => stop .finalize
  | _, _ => stay

theorem beginExactly (s : State) (d : Bool) (delay now : Nat) (e : Input) :
    (step s d delay now e).intent = some .begin ↔ s.phase = .idle ∧ e = .hotkeyDown := by
  simp only [step]; split <;> grind

theorem pressAccounting (s : State) (d : Bool) (delay now : Nat) (e : Input) :
    let out := step s d delay now e
    out.state.press = s.press + (if out.intent = some .begin then 1 else 0) := by
  simp only [step]; split <;> grind

theorem holdBoundary (p t atDown now : Nat) (d : Bool) :
    (step ⟨.pressed atDown, p, t⟩ d 0 now .hotkeyUp).intent = some .finalize ↔
      atDown + 300 ≤ now := by simp [step]; grind

theorem modifierChord (p t atDown now : Nat) (d : Bool) (early : now < atDown + 300) :
    (step ⟨.pressed atDown, p, t⟩ d 300 now .spaceLock).intent = some .abortAccidental := by
  simp [step]; grind

theorem lockBoundary (p t now : Nat) (due : Option Nat) (d : Bool) (delay : Nat) :
    let out := step ⟨.pending due, p, t⟩ d delay now .hotkeyDown
    out.disarm ∧ (out.intent = some .lockIn ↔ ∃ limit, due = some limit ∧ now < limit) := by
  cases due <;> simp [step] <;> grind

theorem invalidatedCannotLock (p t now : Nat) (due : Option Nat) (d : Bool) (delay : Nat) :
    let invalid := step ⟨.pending due, p, t⟩ d delay now .invalidate
    let out := step invalid.state true delay now .hotkeyDown
    out.intent = none ∧ out.state.phase = .pressed now ∧ out.state.press = p := by
  exact ⟨rfl, rfl, rfl⟩

theorem escapeCancels (s : State) (d : Bool) (delay now : Nat) (active : s.phase ≠ .idle) :
    let out := step s d delay now .escDown
    out.state.phase = .idle ∧ out.intent = some .cancel ∧ out.disarm = pending s.phase := by
  cases s; rename_i phase p t; cases phase <;> simp_all [step]

theorem handsFreeStop (p t now : Nat) (d : Bool) (delay : Nat) :
    (step ⟨.locked,p,t⟩ d delay now .hotkeyUp).state.phase = .locked ∧
    (step ⟨.locked,p,t⟩ d delay now .hotkeyDown).intent = some .finalize ∧
    Session.step (.recording true) .finalize = some .finalizing := by
  exact ⟨rfl,rfl,rfl⟩

theorem staleEnd (s : State) (d : Bool) (delay now old : Nat) (stale : old ≠ s.press) :
    (step s d delay now (.ended old)).state = s ∧
    (step s d delay now (.refused old)).state = s := by simp [step, stale]

theorem windowAccounting (s : State) (d : Bool) (delay now : Nat) (e : Input) :
    let out := step s d delay now e
    out.state.timer = s.timer + out.arm.toNat := by
  simp only [step]; split <;> grind

structure Action where
  doubleTap : Bool
  delay : Nat
  now : Nat
  input : Input

def applyAction (s : State) (a : Action) := step s a.doubleTap a.delay a.now a.input

def after (s : State) (xs : List Action) : State :=
  xs.foldl (fun x a => (applyAction x a).state) s

theorem windowsMonotone (s : State) (xs : List Action) : s.timer ≤ (after s xs).timer := by
  induction xs generalizing s with
  | nil => exact Nat.le_refl _
  | cons a xs ih =>
    apply Nat.le_trans _ (ih (applyAction s a).state)
    unfold applyAction
    rw [windowAccounting]
    omega

/-- A callback queued before a re-arm can never close any later window,
    even if no new recording has begun and the press number still matches. -/
theorem retiredTimer (s : State) (a : Action) (xs : List Action)
    (armed : (applyAction s a).arm) (p now : Nat) :
    let later := after (applyAction s a).state xs
    step later true 0 now (.timeout p s.timer) = {state := later} := by
  have h := windowsMonotone (applyAction s a).state xs
  have inc : (applyAction s a).state.timer = s.timer + 1 := by
    unfold applyAction at *
    rw [windowAccounting, armed]; rfl
  intro later
  have stale : s.timer ≠ later.timer := by unfold later; omega
  unfold step; simp only; split <;> grind

-- The Swift shared vector records these observable effects per event.
abbrev Observation := Nat × Bool × Bool × Option Intent × Bool × Bool

def trace (s : State) : List Action → List Observation
  | [] => []
  | a :: xs =>
    let out := applyAction s a
    (out.state.press, held out.state.phase, out.state.phase != .idle,
      out.intent, out.arm, out.disarm) :: trace out.state xs

end Gesture
