/-
One folded wrong form at a time, in DictionaryStore.prioritized order.
A term cannot be its own misspelling. Unrelated rows project to .other.
Lean 4.37.1, Theorem Proving in Lean 4, Induction and Recursion, 2026-12-28.
-/
namespace Dictionary

inductive Row where
  | other
  | term (user casing : Bool) (id : Nat)
  | spelling (learned : Bool) (id : Nat)

def claims : Row → Bool
  | .term user .. => user
  | .spelling learned _ => !learned
  | .other => false

def spellings (claimed above : Bool) : List Row → List Nat
  | [] => []
  | .other :: rs => spellings claimed above rs
  | .term .. :: rs => spellings claimed true rs
  | .spelling learned id :: rs =>
    if learned && (claimed || above) then spellings claimed above rs
    else id :: spellings claimed above rs

def explicitRules : List Row → List Nat
  | [] => []
  | .spelling false id :: rs => id :: explicitRules rs
  | _ :: rs => explicitRules rs

def casing : Row → Option Nat
  | .term _ true id => some id
  | _ => none

def rules (rs : List Row) : List Nat :=
  spellings (rs.any claims) false rs ++ rs.filterMap casing

/-- A user claim anywhere or a higher-ranked term removes every remaining
    guess and preserves every explicit spelling in its original order. -/
theorem protectedSuffix (rs : List Row) (claimed above : Bool)
    (protectedKey : claimed || above) :
    spellings claimed above rs = explicitRules rs := by
  induction rs generalizing above with
  | nil => rfl
  | cons r rs ih =>
    cases r with
    | other => exact ih above protectedKey
    | term => exact ih true (by simp)
    | spelling learned id =>
      cases learned <;> simp [spellings, explicitRules, protectedKey, ih above protectedKey]

theorem userPriority (rs : List Row) (owner : r ∈ rs) (user : claims r = true) :
    rules rs = explicitRules rs ++ rs.filterMap casing := by
  have found : rs.any claims = true := List.any_eq_true.mpr ⟨r, owner, user⟩
  rw [rules, protectedSuffix rs _ _ (by simp [found])]

/-- Even a starred guess before the first explicit rule cannot win. -/
theorem firstExplicit (before after : List Row) (id : Nat) (first : explicitRules before = []) :
    (rules (before ++ .spelling false id :: after)).head? = some id := by
  rw [userPriority _ (r := .spelling false id) (by simp) rfl]
  suffices ∀ tail, explicitRules (before ++ .spelling false id :: after) ++ tail =
      id :: (explicitRules after ++ tail) by rw [this]; rfl
  induction before with
  | nil => intro; rfl
  | cons r rs ih =>
    cases r with
    | spelling learned _ => cases learned <;> simp_all [explicitRules]
    | _ => exact ih first

/-- A casing rule is a fallback even if the cased term outranks the alias. -/
theorem casingFallback (rs : List Row) (noneLeft : spellings (rs.any claims) false rs = []) :
    rules rs = rs.filterMap casing := by simp [rules, noneLeft]

-- At one input position, matching nonempty literal prefixes are comparable
-- by length. A longer prefix also has strictly more UTF-16 units.
structure Rule where
  wrong : List Nat
  right : List Nat

def best : List Rule → Option Rule
  | [] => none
  | r :: rs =>
    match best rs with
    | none => some r
    | some b => if b.wrong.length ≤ r.wrong.length then some r else some b

theorem bestEmpty (rs : List Rule) : best rs = none ↔ rs = [] := by
  cases rs with
  | nil => simp [best]
  | cons r rs => rw [best]; split <;> simp <;> split <;> simp

theorem longest (rs : List Rule) (winner : best rs = some b) :
    b ∈ rs ∧ ∀ r ∈ rs, r.wrong.length ≤ b.wrong.length := by
  induction rs generalizing b with
  | nil => contradiction
  | cons r rs ih =>
    rw [best] at winner
    cases h : best rs with
    | none =>
      rw [h] at winner
      cases winner
      simp [(bestEmpty _).mp h]
    | some w =>
      obtain ⟨member, bound⟩ := ih h
      rw [h] at winner
      simp only at winner
      split at winner <;> cases winner <;> simp_all <;> grind

theorem firstTie (r : Rule) (rs : List Rule)
    (maximal : ∀ s ∈ rs, s.wrong.length ≤ r.wrong.length) :
    best (r :: rs) = some r := by
  rw [best]
  split
  · rfl
  · rename_i w h
    exact ite_eq_left (maximal w (longest rs h).1)

def matchAt (rs : List Rule) (input : List Nat) : Option Rule :=
  best (rs.filter fun r => !r.wrong.isEmpty && r.wrong.isPrefixOf input)

-- Fuel counts original tokens. Each branch consumes at least one.
def rewrite (rs : List Rule) : Nat → List Nat → List Nat
  | 0, xs => xs
  | _ + 1, [] => []
  | n + 1, x :: xs =>
    match matchAt rs (x :: xs) with
    | none => x :: rewrite rs n xs
    | some r => r.right ++ rewrite rs n (xs.drop (r.wrong.length - 1))

/-- The suffix depends only on the unconsumed input, even if the replacement
    is itself a match or introduces a longer match across the boundary. -/
theorem singlePass (rs : List Rule) (n x : Nat) (xs : List Nat)
    (hit : matchAt rs (x :: xs) = some r) :
    0 < r.wrong.length ∧
    rewrite rs (n + 1) (x :: xs) =
      r.right ++ rewrite rs n ((x :: xs).drop r.wrong.length) := by
  have member := (List.mem_filter.mp (longest _ hit).1).2
  have pos : 0 < r.wrong.length := by simp at member; grind
  refine ⟨pos, ?_⟩
  rw [rewrite, hit]
  cases h : r.wrong.length with
  | zero => omega
  | succ k => simp [h]

/-- Once there is one step per original token, additional fuel cannot
    expose another rewrite, however long a replacement becomes. -/
theorem sufficient (rs : List Rule) (xs : List Nat) (n m : Nat)
    (a : xs.length ≤ n) (b : xs.length ≤ m) :
    rewrite rs n xs = rewrite rs m xs := by
  induction n generalizing xs m with
  | zero =>
    simp at a
    subst xs
    cases m <;> rfl
  | succ n ih =>
    cases xs with
    | nil => cases m <;> rfl
    | cons x xs =>
      cases m with
      | zero => simp at b
      | succ m =>
        simp only [List.length_cons] at a b
        rw [rewrite, rewrite]
        split
        · rw [ih xs m (by omega) (by omega)]
        · rw [ih _ m (by simp; omega) (by simp; omega)]

end Dictionary
