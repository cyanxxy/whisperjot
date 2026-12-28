import Stream

/- After setup, count the end send and its successful return separately.
   A server may finish between them. The modeled observation ends when
   finish takes its snapshot. Word lists abstract final text pieces. -/
namespace Turn

inductive Event where
  | preview (words : List Nat)
  | final (words : List Nat)
  | beginEnd | flushed | sendFailed | receiveFailed | complete | goAway | cancel

structure State where
  sent : Bool := false
  flushed : Bool := false
  ended : Bool := false
  failed : Bool := false
  cancelled : Bool := false
  finals : List (List Nat) := []

def step (s : State) : Event → State
  | .preview _ => s
  | .final text => {s with finals := s.finals ++ [text]}
  | .beginEnd => {s with sent := true}
  | .flushed => if s.sent then {s with flushed := true} else s
  | .sendFailed => {s with failed := true}
  | .complete => if s.sent then {s with ended := true} else s
  | .receiveFailed => if s.ended then s else {s with failed := true}
  | .goAway => if s.sent then s else {s with failed := true}
  | .cancel => {s with cancelled := true}

def authoritative : Event → Option (List Nat)
  | .final text => some text
  | _ => none

theorem finalOrder (s : State) (events : List Event) :
    (events.foldl step s).finals = s.finals ++ events.filterMap authoritative := by
  induction events generalizing s with
  | nil => simp
  | cons e es ih =>
    rw [List.foldl_cons, ih]
    cases e <;> simp [step, authoritative, List.filterMap_cons] <;> split <;> rfl

theorem previewsInert (s : State) (events : List Event) :
    events.foldl step s =
      (events.filter (fun e => match e with | .preview _ => false | _ => true)).foldl step s := by
  induction events generalizing s with
  | nil => rfl
  | cons e es ih => cases e <;> simp [step, ih]

-- none means fall back, some [] is the explicit SMART clear.
def answer (smart : Bool) (pieces : List (List Nat)) : Option (List Nat) :=
  if smart then pieces.getLast?
  else if pieces.flatten.isEmpty then none else some pieces.flatten

def usable (s : State) (inTime dropped : Bool) (frames accepted : Nat) :=
  s.flushed && s.ended && !s.failed && !s.cancelled && inTime && !dropped && accepted == frames * 2

def finish (smart : Bool) (s : State) (inTime dropped : Bool) (frames accepted : Nat) :=
  if usable s inTime dropped frames accepted then answer smart s.finals else none

theorem promotionGate (smart : Bool) (s : State) (t d : Bool) (f b : Nat) (words : List Nat) :
    finish smart s t d f b = some words ↔
      s.flushed ∧ s.ended ∧ s.failed = false ∧ s.cancelled = false ∧ t ∧
      d = false ∧ b = f * 2 ∧ answer smart s.finals = some words := by
  simp [finish, usable]; grind

theorem clearExactly (smart : Bool) (pieces : List (List Nat)) :
    answer smart pieces = some [] ↔ smart ∧ pieces.getLast? = some [] := by
  cases smart <;> simp [answer]

theorem latestSmart (earlier : List (List Nat)) (last : List Nat) :
    answer true (earlier ++ [last]) = some last := by simp [answer]

theorem segmentsPreserved (parts : List (List Nat)) (words : List Nat) :
    answer false parts = some words ↔ words ≠ [] ∧ parts.flatten = words := by
  cases h : parts.flatten <;> simp [answer, h] <;> grind

theorem failedForever (s : State) (events : List Event) (failed : s.failed) :
    (events.foldl step s).failed := by
  induction events generalizing s with
  | nil => exact failed
  | cons e es ih => apply ih; cases e <;> simp [step, failed] <;> grind

theorem cancelledForever (s : State) (events : List Event) (cancelled : s.cancelled) :
    (events.foldl step s).cancelled := by
  induction events generalizing s with
  | nil => exact cancelled
  | cons e es ih => apply ih; cases e <;> simp [step, cancelled] <;> grind

theorem endFailureWins (smart : Bool) (s : State) (events : List Event) (t d : Bool) (f b : Nat) :
    finish smart (events.foldl step (step (step s .complete) .sendFailed)) t d f b = none := by
  have failed := failedForever (step (step s .complete) .sendFailed) events rfl
  simp [finish, usable, failed]

theorem earlyCompleteInert (s : State) (early : s.sent = false) :
    step s .complete = s := by simp [step, early]

theorem flushRace (s : State) (sent : s.sent) :
    step (step s .complete) .flushed = step (step s .flushed) .complete := by
  simp [step, sent]

theorem lateDisconnect (s : State) (ended : s.ended) :
    step s .receiveFailed = s := by simp [step, ended]

/-- A promoted result, including a SMART clear, requires all recorded
    packets in order even if the sender was suspended during capture. -/
theorem wholeStream (cap frames : Nat) (events : List Stream.Event) (s : State)
    (smart t dropped : Bool) (text : List Nat) :
    let b := events.foldl (Stream.step cap) {}
    Stream.bytes b.disk = frames * 2 →
    finish smart s t dropped frames (Stream.bytes b.sent) = some text →
    b.disk = b.sent ∧ b.evicted = 0 ∧ b.failed = 0 := by
  intro b disk promoted
  rw [promotionGate] at promoted
  obtain ⟨_, _, fail, lost, same⟩ :=
    Stream.exactDelivery cap b (Stream.conservation cap events) (by grind)
  exact ⟨same, lost, fail⟩

/-- A complete byte count alone cannot establish that the server already
    sent its last piece. This witness records the weaker-ordering risk. -/
theorem lateFinalWitness :
    let s := [Event.final [1], .beginEnd, .flushed, .complete].foldl step {}
    finish false s true false 4 8 = some [1] ∧
      finish false (step s (.final [2])) true false 4 8 = some [1,2] := by
  exact ⟨rfl, rfl⟩

end Turn
