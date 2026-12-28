namespace Learning

-- Project LearningStore onto two evidence keys for the same declined term.
-- Ages are whole seconds since observation. Expiry runs on automatic checks.
structure Evidence where
  first : Option Nat := none
  second : Option Nat := none
  declined : Bool := false
  deriving DecidableEq

inductive Event where
  | spelling (second : Bool) | casing | explicit | decline | allow | reset | wait (seconds : Nat)
  deriving DecidableEq

def fresh (age : Option Nat) : Option Nat := age.filter (· ≤ 2592000)

def bump (age : Option Nat) : Option Nat := if age.isSome then none else some 0

def check (s : Evidence) (e : Event) : Evidence × Bool :=
  match e with
  | .decline => (⟨none, none, true⟩, false)
  | .allow => ({s with declined := false}, false)
  | .reset => ({}, false)
  | .wait n => (⟨s.first.map (· + n), s.second.map (· + n), s.declined⟩, false)
  | .explicit => if s.declined then (s, false) else ({s with first := none}, true)
  | .spelling alt =>
    let x := fresh s.first
    let y := fresh s.second
    if s.declined then (⟨x, y, true⟩, false)
    else if alt then (⟨x, bump y, false⟩, y.isSome)
    else (⟨bump x, y, false⟩, x.isSome)
  | .casing => (⟨fresh s.first, fresh s.second, s.declined⟩, !s.declined)

def ageOf (s : Evidence) (alt : Bool) := if alt then s.second else s.first

theorem spellingThreshold (s : Evidence) (alt : Bool) :
    (check s (.spelling alt)).2 ↔ s.declined = false ∧
      ∃ age, ageOf s alt = some age ∧ age ≤ 2592000 := by
  cases alt <;> cases a : s.first <;> cases b : s.second <;>
    simp [ageOf, check, fresh, Option.filter] <;> grind

theorem singleObservation (s : Evidence) (alt : Bool) (allowed : s.declined = false) :
    let next := check s (.spelling alt)
    ageOf next.1 alt = none ↔ next.2 := by
  cases alt <;> simp [check, allowed, ageOf, bump]
  · cases fresh s.first <;> simp
  · cases fresh s.second <;> simp

theorem otherSpelling (s : Evidence) (alt : Bool) :
    ageOf (check s (.spelling alt)).1 (!alt) = fresh (ageOf s (!alt)) := by
  cases alt <;> cases h : s.declined <;> simp [check, h, ageOf]

theorem expiryBoundary (age : Nat) (alt : Bool) :
    let s := (check {} (.spelling alt)).1
    (check (check s (.wait age)).1 (.spelling alt)).2 ↔ age ≤ 2592000 := by
  cases alt <;> simp [check, bump, fresh]

theorem explicitClears (s : Evidence) (enabled : s.declined = false) :
    (check s .explicit).1.first = none ∧ (check s .explicit).1.second = s.second ∧
      (check s .explicit).2 := by simp [check, enabled]

theorem casingThreshold (s : Evidence) :
    (check s .casing).2 ↔ s.declined = false := by simp [check]

def trace (s : Evidence) : List Event → List Nat
  | [] => []
  | e :: es =>
    let (n, learned) := check s e
    let mask := n.first.isSome.toNat + 2 * n.second.isSome.toNat + 4 * n.declined.toNat + 8 * learned.toNat
    mask :: trace n es

/-- Neither spelling variant, a casing check nor an explicit History fix
    can silently re-enable a refused term. The bounded store may later evict
    the refusal, which is outside this single-term trace. -/
theorem refusalPersists (s : Evidence) (xs : List Event)
    (held : .allow ∉ xs ∧ .reset ∉ xs) :
    trace s (.decline :: xs) = List.replicate (xs.length + 1) 4 := by
  induction xs with
  | nil => rfl
  | cons e xs ih =>
    simp only [List.mem_cons, not_or] at held
    have tail := ih ⟨held.1.2, held.2.2⟩
    rw [List.length_cons, List.replicate_succ, ← tail]
    cases e <;> first | rfl | grind

-- Per-entry semantics of a pending Undo. Absent IDs contribute nothing.
-- A newly created entry is removed as a whole, even after later field edits.
inductive Change where
  | create | casing | spelling | both
  deriving DecidableEq

def join : Change → Change → Change
  | .create, _ | _, .create => .create
  | .casing, .casing => .casing
  | .spelling, .spelling => .spelling
  | _, _ => .both

theorem grouping (a b c : Change) : join (join a b) c = join a (join b c) := by
  cases a <;> cases b <;> cases c <;> rfl

theorem creationDominates (a : Change) (xs : List Change) :
    xs.foldl join a = .create ↔ a = .create ∨ .create ∈ xs := by
  induction xs generalizing a with
  | nil => simp
  | cons b xs ih =>
    rw [List.foldl_cons, ih]
    cases a <;> cases b <;> simp [join]

def changesCase : Change → Bool
  | .casing | .both => true
  | _ => false

def changesAlias : Change → Bool
  | .spelling | .both => true
  | _ => false

theorem fieldUnion (a : Change) (xs : List Change) (prior : a ≠ .create) (existing : .create ∉ xs) :
    changesCase (xs.foldl join a) = (a :: xs).any changesCase ∧
    changesAlias (xs.foldl join a) = (a :: xs).any changesAlias := by
  induction xs generalizing a with
  | nil => simp
  | cons b xs ih =>
    simp only [List.mem_cons, not_or] at existing
    have next := ih (join a b) (by unfold join; grind) existing.2
    rw [List.foldl_cons, next.1, next.2]
    cases a <;> cases b <;> simp_all [join, changesCase, changesAlias]

structure Entry where
  id : Nat
  term : Nat
  star : Bool
  automatic : Bool
  enforce : Bool
  chosen : Bool
  alias : Option Nat
  guessed : Bool
  deriving DecidableEq

def undo (snapshot : Entry) (change : Change) (current : Option Entry) : Option Entry :=
  if current != some snapshot then current
  else match change with
  | .create => if snapshot.automatic then none else current
  | .casing => some {snapshot with enforce := false}
  | .spelling => some {snapshot with alias := none, guessed := false}
  | .both => some {snapshot with enforce := false, alias := none, guessed := false}

theorem staleUndo (old current : Entry) (change : Change) (different : old ≠ current) :
    undo old change (some current) = some current := by simp [undo, Ne.symm different]

theorem explicitChoice (e : Entry) (c : Change) (automaticCase : e.chosen = false) :
    undo e c (some {e with chosen := true}) = some {e with chosen := true} := by
  apply staleUndo
  intro same
  have := congrArg Entry.chosen same
  simp [automaticCase] at this

theorem removalOnly (e : Entry) (c : Change) (current : Entry) :
    undo e c (some current) = none ↔ e = current ∧ c = .create ∧ e.automatic := by
  cases c <;> simp [undo] <;> grind

theorem manualIdentity (e : Entry) (c : Change) (manual : e.automatic = false) :
    ∃ saved, undo e c (some e) = some saved ∧ saved.id = e.id ∧ saved.star = e.star ∧
      saved.term = e.term ∧ saved.chosen = e.chosen := by
  cases c <;> simp [undo, manual]

theorem fieldIsolation (e : Entry) :
    (undo e .casing (some e)).map Entry.alias = some e.alias ∧
    (undo e .spelling (some e)).map Entry.enforce = some e.enforce := by simp [undo]

theorem undoIdempotent (e : Entry) (c : Change) (row : Option Entry) :
    undo e c (undo e c row) = undo e c row := by
  by_cases same : row = some e
  · subst row
    cases c <;> simp [undo] <;> grind
  · simp [undo, same]

end Learning
