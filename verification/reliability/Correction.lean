/- HistoryDraft's final text decision after any required confirmation.
   Inputs have been trimmed, none denotes an empty draft. The second model
   below separates the stored row from the version presented to the user. -/
namespace Correction

structure Sheet where
  row : Nat
  saved : Option Nat
  base : Nat
  draft : Option Nat
  editing : Bool
  deriving DecidableEq

def shown (s : Sheet) := s.saved.getD s.row

structure Result where
  view : Sheet
  write : Bool
  learn : Bool

def save (s : Sheet) (accepted : Bool) : Result :=
  let closed := {s with editing := false}
  match s.draft with
  | none => ⟨closed, false, false⟩
  | some text =>
    if text = shown s then ⟨closed, false, false⟩
    else if accepted then ⟨{closed with saved := some text}, true, text != s.base⟩
    else ⟨s, true, false⟩

def refresh (s : Sheet) (text : Nat) : Sheet := {s with row := text, saved := none}

theorem changedOnly (s : Sheet) (ok : Bool) :
    (save s ok).write ↔ ∃ text, s.draft = some text ∧ text ≠ shown s := by
  unfold save; split <;> simp_all <;> grind

theorem learnAfterWrite (s : Sheet) (ok : Bool) :
    (save s ok).learn ↔ (save s ok).write ∧ ok ∧ s.draft ≠ some s.base := by
  unfold save; split <;> grind

theorem rejectedDraft (s : Sheet) (attempt : (save s false).write) :
    (save s false).view = s := by
  obtain ⟨text, h, newer⟩ := (changedOnly s false).mp attempt
  simp [save, h, newer]

theorem displayAfterRefusal (s : Sheet) :
    shown (save s false).view = shown s := by
  unfold save; split <;> simp [shown] <;> split <;> rfl

theorem acceptedVisible (s : Sheet) (attempt : (save s true).write) :
    some (shown (save s true).view) = s.draft ∧ (save s true).view.editing = false := by
  obtain ⟨text, h, newer⟩ := (changedOnly s true).mp attempt
  simp [save, h, newer]; rfl

theorem retryAfterFailure (s : Sheet) (attempt : (save s false).write) :
    some (shown (save (save s false).view true).view) = s.draft := by
  rw [rejectedDraft s attempt]
  exact (acceptedVisible s ((changedOnly s true).mpr ((changedOnly s false).mp attempt))).1

theorem refreshedWins (s : Sheet) (ok : Bool) (newer : Nat) :
    shown (refresh (save s ok).view newer) = newer ∧
    (refresh (save s ok).view newer).draft = s.draft := by
  simp [refresh, shown, save]; split <;> grind

structure Version where
  id : Nat
  folder : Nat
  raw : Option Nat
  displayed : Nat
  correction : Nat
  deriving DecidableEq

structure Editor where
  base : Version
  latest : Version
  draft : Nat
  confirmed : Option Version

structure Store where
  row : Version
  readable : Bool
  writable : Bool

def agreed (e : Editor) : Bool :=
  if e.latest = e.base then e.confirmed.isNone else e.confirmed == some e.latest

-- A nonempty draft is ready. A conflict can replace the displayed version,
-- but it cannot implicitly confirm it. A saved fix teaches against its
-- original base, even after the user chose to override a newer answer.
def commit (s : Store) (e : Editor) : Bool :=
  agreed e && s.readable && s.writable && s.row == e.latest && e.draft != e.latest.displayed

def learning (s : Store) (e : Editor) : Option (Nat × Nat) :=
  if commit s e && e.draft != e.base.displayed then some (e.base.displayed, e.draft) else none

def unchanged (s : Store) (e : Editor) : Bool :=
  agreed e && s.readable && s.row == e.latest && e.draft == e.latest.displayed

def keptDraft (s : Store) (e : Editor) : Option Nat :=
  if commit s e || unchanged s e then none else some e.draft

theorem exactVersion (s : Store) (e : Editor) :
    commit s e ↔ agreed e ∧ s.readable ∧ s.writable ∧ s.row = e.latest ∧ e.draft ≠ e.latest.displayed := by
  simp [commit, and_assoc]

theorem changedNeedsConfirmation (s : Store) (e : Editor)
    (changed : e.base ≠ s.row) (written : commit s e) :
    e.confirmed = some s.row := by
  obtain ⟨ok, _, _, same, _⟩ := (exactVersion s e).mp written
  simp [agreed, ←same, Ne.symm changed] at ok
  exact ok

theorem refusedKeepsDraft (s : Store) (e : Editor) (blocked : commit s e = false)
    (rejected : unchanged s e = false) :
    keptDraft s e = some e.draft ∧ learning s e = none := by
  simp [keptDraft, learning, blocked, rejected]

theorem confirmAgain (s : Store) (e : Editor) (different : s.row ≠ e.latest) :
    keptDraft s e = some e.draft ∧ learning s e = none :=
  refusedKeepsDraft s e (by simp [commit, different]) (by simp [unchanged, different])

theorem originalBase (s : Store) (e : Editor) (a b : Nat)
    (learned : learning s e = some (a, b)) :
    a = e.base.displayed ∧ b = e.draft ∧ s.row = e.latest := by
  unfold learning at learned
  split at learned <;> simp_all [exactVersion] <;> grind

theorem restoreOriginal (s : Store) (e : Editor)
    (ready : e.confirmed = some e.latest) (different : e.base.displayed ≠ e.latest.displayed)
    (original : e.draft = e.base.displayed) (current : s.row = e.latest)
    (readable : s.readable) (writable : s.writable) :
    commit s e ∧ learning s e = none := by
  have changed : e.latest ≠ e.base := by intro h; exact different (congrArg Version.displayed h.symm)
  simp [commit, learning, agreed, changed, ready, original, different, current, readable, writable]

end Correction
