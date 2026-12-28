/- RecordDetailSheet.save on the cleaned text. Inputs have been trimmed,
   none denotes an empty draft. A refresh may have changed the row under
   an open editor. The saved override lasts until the next refresh. -/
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
    if text = s.base ∨ text = shown s then ⟨closed, false, false⟩
    else if accepted then ⟨{closed with saved := some text}, true, true⟩
    else ⟨s, true, false⟩

def refresh (s : Sheet) (text : Nat) : Sheet := {s with row := text, saved := none}

theorem changedOnly (s : Sheet) (ok : Bool) :
    (save s ok).write ↔ ∃ text, s.draft = some text ∧ text ≠ s.base ∧ text ≠ shown s := by
  unfold save; split <;> simp_all <;> grind

theorem learnAfterWrite (s : Sheet) (ok : Bool) :
    (save s ok).learn ↔ (save s ok).write ∧ ok := by
  unfold save; split <;> grind

theorem rejectedDraft (s : Sheet) (attempt : (save s false).write) :
    (save s false).view = s := by
  obtain ⟨text, h, diff, newer⟩ := (changedOnly s false).mp attempt
  simp [save, h, diff, newer]

theorem displayAfterRefusal (s : Sheet) :
    shown (save s false).view = shown s := by
  unfold save; split <;> simp [shown] <;> split <;> rfl

theorem acceptedVisible (s : Sheet) (attempt : (save s true).write) :
    some (shown (save s true).view) = s.draft ∧ (save s true).view.editing = false := by
  obtain ⟨text, h, diff, newer⟩ := (changedOnly s true).mp attempt
  simp [save, h, diff, newer]; rfl

theorem retryAfterFailure (s : Sheet) (attempt : (save s false).write) :
    some (shown (save (save s false).view true).view) = s.draft := by
  rw [rejectedDraft s attempt]
  exact (acceptedVisible s ((changedOnly s true).mpr ((changedOnly s false).mp attempt))).1

theorem refreshedWins (s : Sheet) (ok : Bool) (newer : Nat) :
    shown (refresh (save s ok).view newer) = newer ∧
    (refresh (save s ok).view newer).draft = s.draft := by
  simp [refresh, shown, save]; split <;> grind

end Correction
