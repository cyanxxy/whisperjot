/-
RecoveryScanner.scanAndRecover, SessionMeta.read and RecoveryTriage.
Rows are ordered newest first. Provider identifiers are opaque, including
identifiers that this build does not know. Only a missing ID is legacy.
Lean 4.37.1, Induction and Recursion, checked 2026-12-28.
-/
namespace Recovery

inductive Decision where
  | surfaceStoredTranscript | failNoAudio | autoTranscribe | manualRetry
  deriving DecidableEq

def triage (words audio first : Bool) : Decision :=
  if words then .surfaceStoredTranscript
  else if !audio then .failNoAudio
  else if first then .autoTranscribe else .manualRetry

theorem wordsFirst (w a f : Bool) :
    triage w a f = .surfaceStoredTranscript ↔ w := by
  unfold triage; split <;> grind

theorem missingAudio (w a f : Bool) :
    triage w a f = .failNoAudio ↔ w = false ∧ a = false := by
  unfold triage; grind

theorem uploadGate (w a f : Bool) :
    triage w a f = .autoTranscribe ↔ w = false ∧ a ∧ f := by
  unfold triage; grind

def matchesProvider (saved : Option Nat) (selected : Nat) : Bool :=
  match saved with
  | none => true
  | some id => id == selected

theorem providerIsolation (saved : Option Nat) (a b : Nat)
    (first : matchesProvider saved a) (second : matchesProvider saved b) :
    a = b ∨ saved = none := by
  cases saved <;> simp_all [matchesProvider]

-- The on-disk permit is valid only for the exact one-byte value [1].
def admitted (required : Bool) (file : Option (List Nat)) : Bool :=
  !required || file == some [1]

theorem failClosed (file : Option (List Nat)) :
    admitted true file ↔ file = some [1] := by simp [admitted]

-- A successful metadata replacement writes cancelled. Only if that
-- replacement fails does the coordinator truncate the pre-created permit.
def interruptedAfterCancel (marker revoke finalWrite : Bool) : Bool :=
  if finalWrite || marker then false
  else admitted true (if revoke then some [] else some [1])

theorem cancelPersistence (marker revoke finalWrite : Bool) :
    interruptedAfterCancel marker revoke finalWrite = true ↔
      marker = false ∧ revoke = false ∧ finalWrite = false := by
  cases marker <;> cases revoke <;> cases finalWrite <;> decide

structure Row where
  id : Nat
  previousRun : Bool
  interrupted : Bool
  permit : Bool
  unchanged : Bool
  words : Bool
  audio : Bool
  saved : Option Nat

def candidate (r : Row) := r.previousRun && r.interrupted && r.permit

-- A changed reread skips the operation, but the slot was already consumed.
def action (selected : Nat) (slot : Bool) (r : Row) : Option Decision :=
  if candidate r && r.unchanged then
    some (triage r.words r.audio (slot && matchesProvider r.saved selected))
  else none

def uploads (selected : Nat) (slot : Bool) : List Row → List Nat
  | [] => []
  | r :: rs =>
    let tail := uploads selected (slot && !candidate r) rs
    if action selected slot r = some .autoTranscribe then r.id :: tail else tail

theorem exactAdmission (s : Nat) (slot : Bool) (r : Row) :
    action s slot r = some .autoTranscribe ↔
      r.previousRun ∧ r.interrupted ∧ r.permit ∧ r.unchanged ∧ r.words = false ∧
      r.audio ∧ slot ∧ matchesProvider r.saved s := by
  simp [action, candidate, uploadGate]; grind

theorem priorServiceOnly (s id : Nat) (r : Row) (saved : r.saved = some id)
    (different : s ≠ id) (eligible : candidate r) (same : r.unchanged)
    (noWords : r.words = false) (audio : r.audio) :
    action s true r = some .manualRetry := by
  simp [action, eligible, same, triage, saved, noWords, audio, matchesProvider, Ne.symm different]

theorem spent (s : Nat) (rs : List Row) : uploads s false rs = [] := by
  induction rs <;> simp_all [uploads, exactAdmission]

theorem skipLive (s : Nat) (slot : Bool) (r : Row) (rs : List Row)
    (live : r.previousRun = false) :
    uploads s slot (r :: rs) = uploads s slot rs := by
  simp [uploads, exactAdmission, candidate, live]

theorem revokedNeverConsumes (s : Nat) (r : Row) (rs : List Row) (revoked : r.permit = false) :
    uploads s true (r :: rs) = uploads s true rs := by
  simp [uploads, exactAdmission, candidate, revoked]

/-- Older rows cannot inherit the first interrupted row's automatic slot,
    even if that row had stored text, changed on disk or used another service. -/
theorem firstCandidate (s : Nat) (r : Row) (rs : List Row) (eligible : candidate r) :
    uploads s true (r :: rs) =
      if action s true r = some .autoTranscribe then [r.id] else [] := by
  simp [uploads, eligible, spent]

theorem onePerScan (s : Nat) (rs : List Row) : (uploads s true rs).length ≤ 1 := by
  induction rs with
  | nil => simp [uploads]
  | cons r rs ih =>
    by_cases h : candidate r
    · rw [firstCandidate s r rs h]; split <;> simp
    · simpa [uploads, action, h] using ih

/-- A request is always traceable to an unchanged admitted row. -/
theorem provenance (s id : Nat) (rs : List Row) (sent : id ∈ uploads s true rs) :
    ∃ r ∈ rs, r.id = id ∧ action s true r = some .autoTranscribe := by
  induction rs with
  | nil => simp [uploads] at sent
  | cons r rs ih =>
    by_cases h : candidate r
    · rw [firstCandidate s r rs h] at sent
      split at sent <;> simp_all <;> grind
    · simp [uploads, action, h] at sent
      obtain ⟨x, mem, rest⟩ := ih sent
      exact ⟨x, List.mem_cons_of_mem _ mem, rest⟩

end Recovery
