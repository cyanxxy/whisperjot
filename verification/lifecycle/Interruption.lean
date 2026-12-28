import Session

/- One admitted capture, nonempty speech and a working metadata store.
   Sleep and quit may race the stop callback. A drain stands for one
   eligible, serialized History retry, with the provider check already made. -/
namespace Interruption

inductive Stage where
  | capture | stopping | saved | held | queued | recovered | cancelled
  | transcribing | inserted
  deriving DecidableEq

structure State where
  stage : Stage := .capture
  sleeping : Bool := false
  interrupted : Bool := false
  quitting : Bool := false
  deriving DecidableEq

inductive Action where
  | release | sleep | wake | quit | closed | cancel | drain (success : Bool) | answer

def step (s : State) : Action → State
  | .release => if s.stage = .capture then {s with stage := .stopping} else s
  | .sleep =>
    match s.stage with
    | .capture | .stopping => {s with stage := .stopping, sleeping := true, interrupted := true}
    | _ => {s with sleeping := true}
  | .wake => {s with sleeping := false, stage := if s.stage = .held then .queued else s.stage}
  | .quit => {s with quitting := true, stage := if s.stage = .capture then .stopping else s.stage}
  | .closed =>
    if s.stage ≠ .stopping then s
    else if s.quitting then {s with stage := .saved}
    else if s.interrupted then {s with stage := if s.sleeping then .held else .queued}
    else {s with stage := .transcribing}
  | .cancel =>
    match s.stage with
    | .capture | .stopping | .transcribing => {s with stage := .cancelled}
    | _ => s
  | .drain ok => if s.stage = .queued && ok then {s with stage := .recovered} else s
  | .answer => if s.stage = .transcribing then {s with stage := .inserted} else s

def safe (s : State) : Prop :=
  s.stage ≠ .transcribing ∧ s.stage ≠ .inserted ∧ (s.interrupted ∨ s.quitting ∨ s.stage = .cancelled)

theorem interruptionStep (s : State) (a : Action) (before : safe s) : safe (step s a) := by
  cases a <;> simp only [safe, step] at * <;> grind

/-- Neither a wake before stop completes nor repeated wake, drain, reply
    and cancellation callbacks can restore foreground delivery. -/
theorem historyOnly (s : State) (xs : List Action) (before : safe s) :
    safe (xs.foldl step s) := by
  induction xs generalizing s with
  | nil => exact before
  | cons a xs ih => exact ih _ (interruptionStep s a before)

theorem sleepProtects (s : State) (xs : List Action)
    (active : s.stage = .capture ∨ s.stage = .stopping) :
    safe ((Action.sleep :: xs).foldl step s) := by
  apply historyOnly (step s .sleep) xs
  rcases active with h | h <;> simp [safe, step, h]

theorem quitProtects (s : State) (xs : List Action)
    (active : s.stage = .capture ∨ s.stage = .stopping) :
    safe ((Action.quit :: xs).foldl step s) := by
  apply historyOnly (step s .quit) xs
  rcases active with h | h <;> simp [safe, step, h]

theorem stopOnce (s : State) (xs : List Action) (left : s.stage ≠ .capture) :
    (xs.foldl step s).stage ≠ .capture := by
  induction xs generalizing s with
  | nil => exact left
  | cons a xs ih =>
    apply ih
    cases a <;> simp only [step] <;> grind

theorem heldUntilWake (s : State) (xs : List Action) (held : s.stage = .held)
    (waiting : ∀ a ∈ xs, a ≠ .wake) : (xs.foldl step s).stage = .held := by
  induction xs generalizing s with
  | nil => exact held
  | cons a xs ih =>
    simp only [List.forall_mem_cons] at waiting
    exact ih _ (by cases a <;> simp_all [step]) waiting.2

theorem earlyWake (s : State) (active : s.stage = .stopping) (interrupted : s.interrupted) :
    step (step s .wake) .closed = step (step s .closed) .wake := by
  cases h : s.sleeping <;> cases k : s.quitting <;> simp [step, h, k, active, interrupted]

theorem closeGate (s : State) (stopping : s.stage = .stopping) :
    (step s .closed).stage = .transcribing ↔ s.interrupted = false ∧ s.quitting = false := by
  simp [step, stopping]; grind

theorem recoveredStable (s : State) (xs : List Action) (done : s.stage = .recovered) :
    (xs.foldl step s).stage = .recovered := by
  induction xs generalizing s with
  | nil => exact done
  | cons a xs ih =>
    apply ih
    cases a <;> simp [step, done]

theorem queueReceipt (locked : Bool) (later : List Session.Event)
    (same : .hotkeyBegin ∉ later) :
    Session.run (.recording locked) (.finalize :: .audioFinalized :: .queuedForRetry :: later) =
      .done .queuedForRetry := by
  cases locked <;> exact Session.terminalStable _ later rfl same

end Interruption
