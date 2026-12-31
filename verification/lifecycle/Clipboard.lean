/- One shared PasteInserter. Payload identity alone never confers ownership.
   Revision numbers strictly increase. Check-and-replace is one abstract
   operation, so intervening native pasteboard calls remain a boundary. -/
namespace Clipboard

inductive Cell where
  | empty | user (id : Nat) | concealed | transcript (id : Nat) | copy (id : Nat)
  deriving DecidableEq

def restorable : Cell → Cell
  | .user id => .user id
  | _ => .empty

structure Pending where
  revision : Nat
  original : Cell

structure State where
  revision : Nat := 0
  value : Cell := .user 0
  pending : Option Pending := none

inductive Action where
  | user (id : Nat) | clear | concealed | paste (id : Nat) | copy (id : Nat)
  | restore | failed (revision id : Nat) | posted

def owns (s : State) (tag : Nat) : Bool :=
  s.revision == tag && s.pending.any (fun p => p.revision == tag)

def snapshot (s : State) : Cell :=
  match s.pending with
  | some p => if p.revision = s.revision then p.original else restorable s.value
  | none => restorable s.value

def publish (s : State) (text : Nat) : State :=
  ⟨s.revision + 1, .copy text, none⟩

def restore (s : State) : State :=
  match s.pending, s.value with
  | some p, .transcript _ =>
    if s.revision = p.revision then ⟨s.revision + 1, p.original, none⟩ else {s with pending := none}
  | _, _ => {s with pending := none}

/- A failed post or unread promise that has lost permission to copy.
   The marker identifies this operation, independently of the payload.
   No restore timer has been set yet. -/
def refuse (s : State) (tag marker : Nat) : State :=
  if owns s tag && s.value == .transcript marker then restore s else s

theorem refusalReturnsOriginal (s : State) (p : Pending) (marker : Nat)
    (owner : s.pending = some p) (revision : s.revision = p.revision)
    (present : s.value = .transcript marker) :
    (refuse s p.revision marker).value = p.original ∧
      (refuse s p.revision marker).pending = none := by
  simp [refuse, owns, owner, revision, present, restore]

theorem refusalPreservesOthers (s : State) (tag marker : Nat)
    (changed : s.value ≠ .transcript marker ∨ s.revision ≠ tag ∨
      ∀ p, s.pending = some p → p.revision ≠ tag) :
    refuse s tag marker = s := by
  cases h : s.pending <;> simp [refuse, owns, h] at * <;> grind

-- Each row is a witness against a different weakening of refusal.
theorem refusalControls (id : Nat) :
    let s : State := ⟨7, .transcript id, some ⟨7, .user 1⟩⟩
    (refuse s 7 id).value ≠ s.value ∧
    (refuse s 7 (id+1)).value ≠ (restore s).value ∧
    (refuse s 6 id).value ≠ (restore s).value := by
  simp [refuse, owns, restore]

def step (s : State) : Action → State
  | .user id => {s with revision := s.revision + 1, value := .user id}
  | .clear => {s with revision := s.revision + 1, value := .empty}
  | .concealed => {s with revision := s.revision + 1, value := .concealed}
  | .paste id => ⟨s.revision + 1, .transcript id, some ⟨s.revision + 1, snapshot s⟩⟩
  | .copy id => publish s id
  | .restore => restore s
  | .failed tag id => if owns s tag then publish s id else s
  | .posted => s

theorem monotone (s : State) (a : Action) : s.revision ≤ (step s a).revision := by
  cases a <;> simp [step, publish, restore] <;> grind

theorem revisionsAdvance (s : State) (xs : List Action) :
    s.revision ≤ (xs.foldl step s).revision := by
  induction xs generalizing s with
  | nil => exact Nat.le_refl _
  | cons a xs ih => exact Nat.le_trans (monotone s a) (ih _)

theorem failedPostGate (s : State) (tag id : Nat) :
    (step s (.failed tag id)).revision > s.revision ↔
      s.revision = tag ∧ ∃ p, s.pending = some p ∧ p.revision = tag := by
  cases h : s.pending <;> simp [step, owns, publish, h] <;> grind

/-- An older failed keystroke cannot turn into a new clipboard write,
    even if the latest paste has not finished or its text is identical. -/
theorem supersededFailure (s : State) (xs : List Action) (old new : Nat) :
    let later := xs.foldl step (step s (.paste new))
    step later (.failed s.revision old) = later := by
  intro later
  have bound := revisionsAdvance (step s (.paste new)) xs
  have stale : later.revision ≠ s.revision := by
    change s.revision + 1 ≤ later.revision at bound
    omega
  simp [step, owns, stale]

theorem competingCopy (s : State) (id : Nat) :
    (restore (step s (.user id))).value = .user id := by cases s.pending <;> simp [restore, step] <;> grind

theorem restoreRequiresOwnership (s : State) (changed : (restore s).value ≠ s.value) :
    owns s s.revision ∧ ∃ id, s.value = .transcript id := by
  unfold restore at changed
  split at changed <;> simp_all [owns] <;> grind

theorem idempotent (s : State) : restore (restore s) = restore s := by
  unfold restore; split <;> grind

/-- Pending originals are filtered. A stale snapshot cannot be adopted
    after a foreign write, because a pending revision is never in the future. -/
def valid (s : State) : Prop :=
  ∀ p, s.pending = some p → p.revision ≤ s.revision ∧ restorable p.original = p.original ∧
    (p.revision = s.revision → ∃ id, s.value = .transcript id)

theorem filterTwice (c : Cell) : restorable (restorable c) = restorable c := by cases c <;> rfl

theorem safeSnapshot (s : State) (ok : valid s) : restorable (snapshot s) = snapshot s := by
  cases h : s.pending with
  | none => exact (by simp [snapshot, h, filterTwice])
  | some p =>
    have rule := (ok p h).2.1
    simp [snapshot, h]; split <;> simp [rule, filterTwice]

theorem validStep (s : State) (ok : valid s) (a : Action) : valid (step s a) := by
  cases a with
  | paste => simp [step, valid, safeSnapshot s ok]
  | restore => simp [step, valid, restore]; grind
  | _ => simp [step, valid, publish] at * <;> grind

theorem noSecretRestore (xs : List Action) :
    let s := xs.foldl step {}
    (restore s).value ≠ s.value → restorable (restore s).value = (restore s).value := by
  have invariant : ∀ s, valid s → valid (xs.foldl step s) := by
    induction xs with
    | nil => exact fun _ h => h
    | cons a xs ih => exact fun s h => ih _ (validStep s h a)
  have ok := invariant {} (by simp [valid])
  intro s changed
  obtain ⟨owned, id, value⟩ := restoreRequiresOwnership s changed
  cases h : s.pending with
  | none => simp [owns, h] at owned
  | some p =>
    simp [owns, h] at owned
    have clean := (ok p h).2.1
    simp [restore, value, h, owned, clean]

theorem carryOriginal (s : State) (payload : Nat) :
    snapshot (step s (.paste payload)) = snapshot s := by simp [step, snapshot]

theorem rapidPastes (s : State) (ids : List Nat) (last : Nat) :
    let prior := (ids.map Action.paste).foldl step s
    (restore (step prior (.paste last))).value = snapshot s := by
  induction ids generalizing s with
  | nil => simp [restore, step]
  | cons id ids ih =>
    rw [List.map_cons, List.foldl_cons]
    exact (ih (step s (.paste id))).trans (carryOriginal s id)

def trace (s : State) : List Action → List Cell
  | [] => []
  | a :: xs => (step s a).value :: trace (step s a) xs

end Clipboard
