/-
DictionaryStore.sanitizedVocabulary after ranking, sanitizing and deduplication.
The input has already been capped to the provider's term limit. Starred terms
form a prefix. Term identity is opaque and size counts UTF-8 bytes.
Lean 4.37.1, Linked Lists and Induction and Recursion, checked 2026-12-28.
-/
namespace Vocabulary

def slots (cap stars own hints : Nat) : Nat × Nat :=
  if own + hints ≤ cap then (own, hints)
  else
    let reserve := min hints (min 30 (cap - stars))
    (min own (cap - reserve), reserve)

theorem termLimit (cap stars own hints : Nat) :
    (slots cap stars own hints).1 + (slots cap stars own hints).2 ≤ cap := by
  unfold slots
  split <;> simp only <;> omega

theorem starsFirst (cap stars own hints : Nat) (ranked : stars ≤ own) (bounded : own ≤ cap) :
    stars ≤ (slots cap stars own hints).1 := by
  unfold slots
  split <;> simp only <;> omega

/-- Within the screen reader's limit, every available slot is used.
    Starred terms have first claim, then hints, then the remaining terms. -/
theorem allocation (cap stars own hints : Nat) (ranked : stars ≤ own)
    (bounded : own ≤ cap) (screen : hints ≤ 30) :
    (slots cap stars own hints).2 = min hints (cap - stars) ∧
    (slots cap stars own hints).1 + (slots cap stars own hints).2 = min cap (own + hints) := by
  unfold slots
  split <;> simp only <;> omega

variable {α : Type}

def combine (cap stars : Nat) (own hints : List α) : List α :=
  let n := slots cap stars own.length hints.length
  own.take n.1 ++ hints.take n.2

theorem countBound (cap stars : Nat) (own hints : List α) :
    (combine cap stars own hints).length ≤ cap := by
  have bound := termLimit cap stars own.length hints.length
  simp [combine]
  omega

theorem protectedTerms (cap stars : Nat) (own hints : List α)
    (ranked : stars ≤ own.length) (bounded : own.length ≤ cap) :
    (combine cap stars own hints).take stars = own.take stars := by
  have h := starsFirst cap stars own.length hints.length ranked bounded
  unfold combine
  rw [List.take_append_of_le_length (by simp; omega), List.take_take, Nat.min_eq_left h]

variable (size : α → Nat)

def cost : List α → Nat
  | [] => 0
  | a :: xs => size a + 1 + cost xs

def fit : Nat → List α → List α
  | _, [] => []
  | budget, a :: xs =>
    if size a + 1 ≤ budget then a :: fit (budget - (size a + 1)) xs else []

theorem byteLimit (budget : Nat) (xs : List α) : cost size (fit size budget xs) ≤ budget := by
  induction xs generalizing budget with
  | nil => simp [fit, cost]
  | cons a xs ih =>
    rw [fit]
    split
    · have h := ih (budget - (size a + 1))
      rw [cost]
      omega
    · simp [cost]

/-- Never skip an expensive term to admit a cheaper one later. -/
theorem orderedPrefix (budget : Nat) (xs : List α) :
    (fit size budget xs) <+: xs := by
  induction xs generalizing budget with
  | nil => simp [fit]
  | cons a xs ih =>
    rw [fit]
    split
    · simpa using ih (budget - (size a + 1))
    · simp

/-- Every affordable prefix survives. Combined with byteLimit and
    orderedPrefix this characterizes the unique maximal prefix. -/
theorem maximal (budget : Nat) (xs ys : List α) (affordable : cost size xs ≤ budget) :
    xs <+: fit size budget (xs ++ ys) := by
  induction xs generalizing budget with
  | nil => simp
  | cons a xs ih =>
    rw [cost] at affordable
    rw [List.cons_append, fit, ite_eq_left (by omega)]
    simpa using ih (budget - (size a + 1)) (by omega)

/-- Adding screen hints leaves the same visible starred prefix, even when
    the byte cap cuts through the stars themselves. -/
theorem stableStars (budget cap : Nat) (stars rest hints : List α)
    (bounded : stars.length + rest.length ≤ cap) :
    (fit size budget (combine cap stars.length (stars ++ rest) hints)).take stars.length =
      fit size budget stars := by
  have takeFit : ∀ (xs : List α) (n b : Nat),
      (fit size b xs).take n = fit size b (xs.take n) := by
    intro xs
    induction xs with
    | nil => simp [fit]
    | cons a xs ih =>
      intro n b
      cases n with
      | zero => simp [fit]
      | succ n => simp only [fit, List.take_succ_cons]; split <;> simp [ih]
  rw [takeFit, protectedTerms _ _ _ _ (by simp) (by simpa using bounded)]
  simp

end Vocabulary
