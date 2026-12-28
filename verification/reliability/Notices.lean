import Learning

/- EditLearningCoordinator.Learned.merging projected onto stable IDs,
   latest payloads and the fields to undo. -/
namespace Notices
open Learning

structure Item where
  id : Nat
  payload : Nat
  change : Change

def add (xs : List Item) (x : Item) : List Item :=
  match xs with
  | [] => [x]
  | y :: ys =>
    if y.id = x.id then {x with change := join y.change x.change} :: ys
    else y :: add ys x

def ids (xs : List Item) := xs.map Item.id

theorem stableOrder (xs : List Item) (x : Item) :
    ids (add xs x) = if x.id ∈ ids xs then ids xs else ids xs ++ [x.id] := by
  induction xs with
  | nil => simp [add, ids]
  | cons y ys ih =>
    rw [add]; split
    · simp_all [ids]
    · simp [ids] at *; grind

theorem unique (xs : List Item) (x : Item) (distinct : (ids xs).Nodup) :
    (ids (add xs x)).Nodup := by
  rw [stableOrder]; split
  · exact distinct
  · simp [List.nodup_append, distinct]; grind

theorem historyUnique (xs ys : List Item) (distinct : (ids xs).Nodup) :
    (ids (ys.foldl add xs)).Nodup := by
  induction ys generalizing xs with
  | nil => exact distinct
  | cons y ys ih => exact ih _ (unique xs y distinct)

def lookup (id : Nat) : List Item → Option Item
  | [] => none
  | x :: xs => if id = x.id then some x else lookup id xs

theorem newest (xs : List Item) (x : Item) :
    (lookup x.id (add xs x)).map Item.payload = some x.payload := by
  induction xs with
  | nil => simp [lookup, add]
  | cons y ys ih =>
    rw [add]; split <;> simp_all [lookup] <;> grind

theorem unrelated (xs : List Item) (x : Item) (id : Nat) (other : id ≠ x.id) :
    lookup id (add xs x) = lookup id xs := by
  induction xs with
  | nil => simp [lookup, add, other]
  | cons y ys ih =>
    rw [add]; split <;> simp_all [lookup]

theorem mergedFields (xs : List Item) (x : Item) :
    (lookup x.id (add xs x)).map Item.change =
      some (match lookup x.id xs with
        | none => x.change
        | some old => join old.change x.change) := by
  induction xs with
  | nil => simp [add, lookup]
  | cons y ys ih =>
    rw [add]; split <;> simp_all [lookup] <;> grind

theorem headline (x : Item) (xs ys : List Item) :
    (ids (ys.foldl add (x :: xs))).head? = some x.id := by
  suffices ∀ rows, (ids rows).head? = some x.id →
      (ids (ys.foldl add rows)).head? = some x.id from this (x :: xs) rfl
  induction ys with
  | nil => exact fun _ h => h
  | cons a rest ih =>
    intro rows first
    apply ih
    rw [stableOrder]
    cases rows <;> simp_all [ids] <;> split <;> rfl

end Notices
