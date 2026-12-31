import Retention

/- A manual Retry of a readable row. Ordinals stand for fresh correction
   IDs. Raw length is measured in UTF-16 units, independent of word identity.
   The projection tracks saved words, audio presence and the user receipt. -/
namespace Revision

structure Words where
  raw : Option Nat
  clean : Option Nat
  incomplete : Bool
  units : Nat
  revision : Nat
  deriving DecidableEq

def Words.record (w : Words) : Retention.Record :=
  ⟨0, w.raw, w.clean, w.incomplete, false⟩

inductive Receipt where
  | none | gone | deleted | failed | kept | correction | saveFailed | full | partialText
  deriving DecidableEq

structure State where
  words : Words
  audio : Bool := true
  existsOnDisk : Bool := true
  snapshot : Option Words := none
  called : Bool := false
  receipt : Receipt := .none
  deriving DecidableEq

structure Result where
  raw : Nat
  clean : Nat
  incomplete : Bool
  units : Nat

def stronger (old : Words) (answer : Result) : Bool :=
  !answer.incomplete || (old.raw.isNone && old.clean.isNone) ||
    (old.raw.isSome && old.incomplete && answer.units > old.units)

def start (s : State) : State :=
  if !s.existsOnDisk then {s with receipt := .deleted}
  else if !s.audio then {s with receipt := .gone}
  else {s with snapshot := some s.words, called := true}

def edit (text : Nat) (s : State) : State :=
  if s.existsOnDisk then
    {s with words := {s.words with clean := some text, revision := s.words.revision + 1}}
  else s

def verdict (s : State) (old : Words) (reply : Option Result) (writable : Bool) : Receipt :=
  if !s.existsOnDisk then .deleted
  else match reply with
  | none => if old.raw.isSome || old.clean.isSome then .kept else .failed
  | some answer =>
    if s.words.revision != old.revision || s.words.clean != old.clean then .correction
    else if !stronger old answer then .kept
    else if !writable then .saveFailed
    else if answer.incomplete then .partialText else .full

def finish (days : Int) (writable : Bool) (reply : Option Result) (s : State) : State :=
  match s.snapshot with
  | none => s
  | some old =>
    let note := verdict s old reply writable
    let done := {s with snapshot := none, receipt := note}
    match reply with
    | some a =>
      if note = .full ∨ note = .partialText then
        let w : Words := ⟨some a.raw, some a.clean, a.incomplete, a.units, old.revision⟩
        {done with words := w, audio := s.audio && !Retention.immediate days w.record (some w.record)}
      else done
    | none => done

theorem commitGate (s : State) (old : Words) (a : Result) (write : Bool) :
    (verdict s old (some a) write = .full ∨ verdict s old (some a) write = .partialText) ↔
      s.existsOnDisk ∧ s.words.revision = old.revision ∧ s.words.clean = old.clean ∧
      stronger old a ∧ write := by
  simp [verdict]; grind

theorem partialImproves (old : Words) (a : Result) (prior : old.raw.isSome)
    (short : a.incomplete) :
    stronger old a ↔ old.incomplete ∧ old.units < a.units := by
  cases h : old.raw <;> simp_all [stronger]

theorem legacyWords (old : Words) (a : Result) (rawAbsent : old.raw = none)
    (clean : old.clean.isSome) (short : a.incomplete) :
    stronger old a = false := by
  cases h : old.clean <;> simp_all [stronger]

theorem noCommit (days : Int) (s : State) (old : Words) (a : Result) (w : Bool)
    (begun : s.snapshot = some old)
    (blocked : ¬ (s.existsOnDisk ∧ s.words.revision = old.revision ∧
      s.words.clean = old.clean ∧ stronger old a ∧ w)) :
    (finish days w (some a) s).words = s.words ∧ (finish days w (some a) s).audio = s.audio := by
  rw [← commitGate] at blocked
  simp [finish, begun, blocked]

theorem refusedSave (days : Int) (s : State) (a : Result) :
    (finish days false (some a) s).words = s.words ∧
    (finish days false (some a) s).audio = s.audio := by
  cases h : s.snapshot with
  | none => simp [finish, h]
  | some old => exact noCommit days s old a false h (by simp)

theorem failedSecondOpinion (days : Int) (s : State) (w : Bool) :
    (finish days w none s).words = s.words ∧ (finish days w none s).audio = s.audio := by
  cases h : s.snapshot <;> simp [finish, h]

theorem staleReply (days : Int) (s : State) (old : Words) (a : Result) (w : Bool)
    (begun : s.snapshot = some old) (changed : s.words.revision ≠ old.revision ∨ s.words.clean ≠ old.clean) :
    (finish days w (some a) s).words = s.words ∧ (finish days w (some a) s).audio = s.audio := by
  exact noCommit days s old a w begun (by grind)

theorem editsAdvance (xs : List Nat) (s : State) (alive : s.existsOnDisk) :
    let later := xs.foldl (fun row text => edit text row) s
    later.words.revision = s.words.revision + xs.length ∧ later.snapshot = s.snapshot := by
  induction xs generalizing s with
  | nil => simp
  | cons x xs ih =>
    have next := ih (edit x s) (by simp [edit, alive])
    simp [edit, alive] at *
    grind

/-- Saving any nonempty series of corrections wins, including a return
    to exactly the text the retry read at its start. -/
theorem revertedEditWins (x : Nat) (xs : List Nat) (s : State) (a : Result) (days : Int)
    (alive : s.existsOnDisk) (audio : s.audio) :
    let later := (x :: xs).foldl (fun row text => edit text row) (start s)
    (finish days true (some a) later).words = later.words := by
  have started : (start s).snapshot = some s.words := by simp [start, alive, audio]
  have next := editsAdvance (x :: xs) (start s) (by simp [start, alive, audio])
  exact (staleReply days _ s.words a true (next.2.trans started)
    (Or.inl (by rw [next.1]; simp [start, alive, audio]))).1

theorem partialKeepsAudio (s : State) (a : Result) (w : Bool) (days : Int) (short : a.incomplete) :
    (finish days w (some a) s).audio = s.audio := by
  cases h : s.snapshot <;> simp [finish, h] <;> split <;>
    simp [Words.record, Retention.partialPreserved, short]

theorem noResurrection (s : State) (reply : Option Result) (w : Bool) (days : Int)
    (deleted : s.existsOnDisk = false) :
    (finish days w reply s).existsOnDisk = false ∧ (finish days w reply s).words = s.words := by
  cases h : s.snapshot <;> cases reply <;> simp [finish, h, verdict, deleted]

inductive Event where
  | beginRetry | answer | correct (value : Nat) | sweep | reindex | delete

def step (days : Int) (reply : Option Result) (s : State) : Event → State
  | .beginRetry => start s
  | .answer => finish days true reply s
  | .correct v => edit v s
  | .sweep => {s with audio := s.audio && !Retention.due days 172800 s.words.record}
  | .reindex => s
  | .delete => {s with existsOnDisk := false, audio := false}

theorem deletionStable (days : Int) (reply : Option Result) (s : State) (xs : List Event)
    (gone : s.existsOnDisk = false) :
    (xs.foldl (step days reply) s).existsOnDisk = false := by
  induction xs generalizing s with
  | nil => exact gone
  | cons e xs ih =>
    apply ih
    cases e <;> simp [step, start, edit, gone, (noResurrection s reply true days gone).1]

theorem neverRestoreAudio (days : Int) (reply : Option Result) (s : State) (xs : List Event)
    (absent : s.audio = false) : (xs.foldl (step days reply) s).audio = false := by
  induction xs generalizing s with
  | nil => exact absent
  | cons e xs ih =>
    apply ih
    cases e <;> simp [step, start, edit, absent, finish] <;> grind

end Revision
