namespace Retention

-- Equality of word values stands for Swift string equality. Distinguish
-- nil from an empty string. A partial flag requires a stored transcript.
structure Record where
  id : Nat
  raw : Option Nat
  clean : Option Nat
  incomplete : Bool
  silent : Bool
  deriving DecidableEq

def eligible (days : Int) (r : Record) : Bool :=
  if days < 0 && r.raw.isSome && r.incomplete then false
  else r.raw.isSome || r.silent

def immediate (days : Int) (memory : Record) (disk : Option Record) : Bool :=
  match disk with
  | none => false
  | some saved =>
    decide (days < 0) && eligible days memory && memory.id == saved.id &&
      memory.raw == saved.raw && memory.clean == saved.clean && eligible days saved

theorem durableWords (days : Int) (m : Record) (disk : Option Record)
    (remove : immediate days m disk) :
    days < 0 ∧ ∃ saved, disk = some saved ∧ m.id = saved.id ∧ m.raw = saved.raw ∧
      m.clean = saved.clean ∧ eligible days m ∧ eligible days saved := by
  cases disk <;> simp_all [immediate] <;> grind

theorem partialPreserved (days : Int) (m : Record) (disk : Option Record)
    (partialText : m.raw.isSome ∧ m.incomplete) :
    immediate days m disk = false := by
  cases disk <;> simp [immediate, eligible, partialText] <;> grind

theorem diskPartialPreserved (days : Int) (m saved : Record)
    (partialText : saved.raw.isSome ∧ saved.incomplete) :
    immediate days m (some saved) = false := by
  simp [immediate, eligible, partialText]; grind

theorem lastCopy (days : Int) (r : Record) (noWords : r.raw = none) (spoken : r.silent = false) :
    eligible days r = false := by simp [eligible, noWords, spoken]

theorem completePurged (days : Int) (r : Record) (neverKeep : days < 0)
    (words : r.raw.isSome) (complete : r.incomplete = false) :
    immediate days r (some r) = true := by simp [immediate, eligible, words, complete, neverKeep]

-- Age is now minus startedAt, in whole seconds. A change to the live
-- setting stops a settings-following sweep at the next eligible file.
def due (days age : Int) (r : Record) : Bool :=
  days != 0 && decide (age > if days < 0 then -60 else days * 86400) && eligible days r

structure Visit where
  row : Record
  age : Int
  current : Int

def sweep (days : Int) : List Visit → List Nat
  | [] => []
  | v :: vs =>
    if due days v.age v.row then
      if v.current = days then v.row.id :: sweep days vs else []
    else sweep days vs

theorem cutoff (days age : Int) (r : Record) (positive : 0 < days) :
    due days age r ↔ days * 86400 < age ∧ (r.raw.isSome ∨ r.silent) := by
  simp [due, eligible, show ¬ days < 0 by omega, show days ≠ 0 by omega]

theorem forever (vs : List Visit) : sweep 0 vs = [] := by
  induction vs <;> simp_all [sweep, due]

theorem neverPartial (r : Record) (age days : Int) (neverKeep : days < 0)
    (partialText : r.raw.isSome ∧ r.incomplete) : due days age r = false := by
  simp [due, eligible, neverKeep, partialText]

/-- Every deletion has a qualifying visit at which the setting was current. -/
theorem sweepWitness (days : Int) (vs : List Visit) (id : Nat) (removed : id ∈ sweep days vs) :
    ∃ v ∈ vs, v.row.id = id ∧ v.current = days ∧ due days v.age v.row := by
  induction vs with
  | nil => simp [sweep] at removed
  | cons v vs ih =>
    rw [sweep] at removed
    simp only [List.mem_cons] at *
    split at removed <;> grind

/-- After observing a changed policy, no later folder is touched by
    the old sweep, even if the user subsequently switches back. -/
theorem stopAtChange (days : Int) (before after : List Visit) (v : Visit)
    (ready : due days v.age v.row) (changed : v.current ≠ days) :
    sweep days (before ++ v :: after) = sweep days before := by
  induction before with
  | nil => simp [sweep, ready, changed]
  | cons x xs ih => simp [sweep, ih]

theorem cancelledSafe (days : Int) (vs : List Visit) (id : Nat)
    (cancelled : ∀ v ∈ vs, v.row.id = id → v.row.raw = none ∧ v.row.silent = false) :
    id ∉ sweep days vs := by
  intro removed
  obtain ⟨v, mem, same, _, purge⟩ := sweepWitness days vs id removed
  obtain ⟨absent, spoken⟩ := cancelled v mem same
  simp [due, lastCopy days v.row absent spoken] at purge

-- File kinds come from the regular-file and exact-name checks. Only
-- completed deletions count. The current run's encoder owns its own file.
inductive Artifact where
  | master | legacy | orphan | active | unrelated
  deriving DecidableEq

def cleanup (kind : Artifact) (regular eligible startup backup success : Bool) : Bool :=
  regular && success && match kind with
  | .master => eligible
  | .legacy | .orphan => eligible || (startup && backup)
  | .active | .unrelated => false

theorem countedOnlyAfterRemoval (kind : Artifact) (r e s b ok : Bool)
    (removed : cleanup kind r e s b ok) :
    r ∧ ok ∧ kind ≠ .active ∧ kind ≠ .unrelated ∧ (e ∨ (s ∧ b)) := by
  cases kind <;> simp_all [cleanup] <;> grind

theorem neverRemoveOnlyCopy (kind : Artifact) (r s ok : Bool) :
    cleanup kind r false s false ok = false := by cases kind <;> simp [cleanup]

theorem masterPolicyIndependent (r e s b ok : Bool) :
    cleanup .master r e s b ok = (r && ok && e) := by simp [cleanup]

theorem previousUploads (e s b : Bool) :
    cleanup .legacy true e s b true = cleanup .orphan true e s b true ∧
    (cleanup .orphan true e s b true ↔ e ∨ (s ∧ b)) := by
  simp [cleanup]

end Retention
