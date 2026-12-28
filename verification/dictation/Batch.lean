import Delivery

/- First-pass batch recognition, 16 kHz. A completed request may have
   returned only whitespace, or words in a rejected language. Thrown
   service errors stay distinct from both. -/
namespace Batch
open Session Delivery

inductive Answer where
  | empty | foreign | valid (short : Bool) | offline | error (reason : Failure)
  deriving DecidableEq

def unusable : Answer → Bool
  | .empty | .foreign => true
  | _ => false

def retry (frames : Nat) (repeatable : Bool) (a : Answer) : Bool :=
  unusable a && decide (frames ≥ 8000) && !repeatable

-- Keep evidence of rejected words if the second answer is empty.
def hear (frames : Nat) (repeatable : Bool) (a b : Answer) : Answer :=
  let last := if retry frames repeatable a then b else a
  if last = .empty ∧ a = .foreign then .foreign else last

theorem resendExactly (n : Nat) (localModel : Bool) (a : Answer) :
    retry n localModel a ↔ (a = .empty ∨ a = .foreign) ∧ n ≥ 8000 ∧ localModel = false := by
  cases a <;> simp [retry, unusable]

theorem noResend (n : Nat) (d : Bool) (a b : Answer) (skip : retry n d a = false) :
    hear n d a b = a := by
  cases a <;> simp [hear, skip]

theorem usableResult (n : Nat) (d : Bool) (a b : Answer) (short : Bool) :
    hear n d a b = .valid short ↔
      a = .valid short ∨ (retry n d a ∧ b = .valid short) := by
  by_cases h : retry n d a = true
  · have := (resendExactly n d a).mp h
    simp [hear, h]; split <;> grind
  · simp [noResend n d a b (by simpa using h), h]

theorem resendError (n : Nat) (d : Bool) (a : Answer) (again : retry n d a) (f : Failure) :
    hear n d a (.error f) = .error f ∧ hear n d a .offline = .offline := by
  simp [hear, again]

theorem emptyEvidence (n : Nat) (d : Bool) (a b : Answer) :
    hear n d a b = .empty ↔ a = .empty ∧ (retry n d a → b = .empty) := by
  by_cases h : retry n d a = true
  · have := (resendExactly n d a).mp h
    simp [hear, h]; split <;> grind
  · simp [noResend n d a b (by simpa using h), h]

inductive Detector where
  | off | unknown | yes | no
  deriving DecidableEq

-- The quiet predicate is the coordinator's trustworthy, low peak
-- without a rise above the room. Noise handling is off in this replay.
def classify (n : Nat) (quiet : Bool) (v : Detector) : Answer → Reply
  | .valid short => .words .batch short
  | .foreign => .failed .validation
  | .offline => .queued
  | .error f => .failed f
  | .empty =>
    if v = .yes then .failed .validation
    else if quiet || n < 8000 then .silent else .failed .validation

structure Observation where
  scans : Nat
  calls : Nat
  result : Reply

-- Nonzero, non-digital-silence capture with no room estimate or gap.
def run (n : Nat) (quiet : Bool) (v : Detector) (d : Bool) (a b : Answer) : Observation :=
  if n < 6400 then ⟨0, 0, .silent⟩
  else if v = .no then ⟨1, 0, .silent⟩
  else ⟨if v = .off then 0 else 1, if retry n d a then 2 else 1,
        classify n quiet v (hear n d a b)⟩

theorem requests (n : Nat) (q : Bool) (v : Detector) (d : Bool) (a b : Answer) :
    let calls := (run n q v d a b).calls
    calls ≤ 2 ∧ (calls = 0 ↔ n < 6400 ∨ v = .no) ∧
      (calls = 2 ↔ v ≠ .no ∧ n ≥ 8000 ∧ d = false ∧ (a = .empty ∨ a = .foreign)) := by
  simp only [run]
  simp only [resendExactly]; grind

/-- After admission, discard requires successful empty replies and no
    positive speech verdict. Rejected words can never be lost this way. -/
theorem discardExactly (n : Nat) (q : Bool) (v : Detector) (d : Bool) (a b : Answer)
    (admitted : 6400 ≤ n) (allowed : v ≠ .no) :
    (run n q v d a b).result = .silent ↔
      v ≠ .yes ∧ (q ∨ n < 8000) ∧ a = .empty ∧ (retry n d a → b = .empty) := by
  rw [← emptyEvidence]
  simp only [run, Nat.not_lt.mpr admitted, allowed, ↓reduceIte]
  cases hear n d a b <;> simp [classify] <;> split <;> simp_all <;> grind

theorem insertionExactly (n : Nat) (q : Bool) (v : Detector) (d : Bool) (a b : Answer) :
    step .transcribing (event (run n q v d a b).result) = some .inserting ↔
      6400 ≤ n ∧ v ≠ .no ∧ ∃ short, a = .valid short ∨ (retry n d a ∧ b = .valid short) := by
  simp only [← usableResult, insertionGate, run]
  split
  · simp [event]; omega
  · split
    · simp_all [event]
    · cases hear n d a b <;> simp_all [event, classify] <;> grind

/-- Carry the answer chosen by the retry helper through the speech gate,
    reducer, ownership check and automatic Return decision. A usable partial
    answer can reach insertion but can never authorize submission. -/
theorem submitFromBatch (n : Nat) (q : Bool) (v : Detector) (d : Bool) (a b : Answer)
    (owner tag : Nat) (gap : Bool) :
    submit ⟨owner, .transcribing⟩ tag (run n q v d a b).result gap ↔
      tag = owner ∧ gap = false ∧ 6400 ≤ n ∧ v ≠ .no ∧
        (a = .valid false ∨ (retry n d a ∧ b = .valid false)) := by
  simp only [submitExactly, ← usableResult, run]
  split
  · simp; grind
  · split
    · simp_all
    · cases hear n d a b <;> simp_all [classify] <;> grind

/-- Going offline on the second attempt queues the recording. Late
    callbacks cannot convert that queue receipt to success or silence. -/
theorem offlineStable (n : Nat) (q : Bool) (v : Detector) (d : Bool) (a : Answer)
    (allowed : v ≠ .no) (again : retry n d a) (es : List Event) (same : .hotkeyBegin ∉ es) :
    Session.run .transcribing (event (run n q v d a .offline).result :: es) = .done .queuedForRetry := by
  have enough := (resendExactly n d a).mp again
  have queued : (run n q v d a .offline).result = .queued := by
    simp [run, show ¬ n < 6400 by omega, allowed, (resendError n d a again .network).2, classify]
  rw [queued, Session.run]
  exact terminalStable (.done .queuedForRetry) es rfl same

end Batch
