namespace Saves

-- CredentialSave, for two overlapping saves of an Azure resource and key.
structure Pair where
  resource : Nat
  key : Option Nat
  deriving DecidableEq

inductive Reply where | accept | reject | offline | refuse deriving DecidableEq

structure Save where
  id : Nat
  resource : Nat
  key : Option Nat      -- none: check the saved key
  base : Pair           -- what was in force when Save was pressed
  version : Nat
  service : Nat
  wanted : Bool := true
  deriving DecidableEq

structure State where
  pair : Pair
  version : Nat := 0
  service : Nat := 0
  newest : Option Nat := none
  open_ : Nat → Option Save := fun _ => none
  commits : List Pair := []

def current (s : State) (v : Save) : Bool :=
  v.wanted && s.newest == some v.id && s.service == v.service && s.version == v.version
    && s.pair.resource == v.base.resource

def close (s : State) (i : Nat) (newest : Option Nat) : State :=
  { s with open_ := fun x => if x = i then none else s.open_ x, newest }

def commit (s : State) (v : Save) : State :=
  let pair : Pair := ⟨v.resource, v.key.or s.pair.key⟩
  let told := v.key.isSome || v.resource != v.base.resource
  { s with pair, version := if v.key.isSome then s.version + 1 else s.version,
           commits := if told then pair :: s.commits else s.commits }

def answer (s : State) (v : Save) (r : Reply) : State :=
  let newest := if s.newest = some v.id then none else s.newest
  if !current s v then close s v.id newest
  else match r with
    | .reject => close s v.id newest
    | .refuse => if v.key.isSome then close s v.id newest else close (commit s v) v.id newest
    | .accept | .offline => close (commit s v) v.id newest

theorem staleAnswerIsInert (s : State) (v : Save) (r : Reply) (h : current s v = false) :
    (answer s v r).pair = s.pair ∧ (answer s v r).commits = s.commits := by
  simp [answer, h, close]

theorem rejectionIsInert (s : State) (v : Save) :
    (answer s v .reject).pair = s.pair ∧ (answer s v .reject).commits = s.commits := by
  unfold answer; split <;> simp [close]

theorem refusedKeyIsInert (s : State) (v : Save) (h : v.key.isSome) :
    (answer s v .refuse).pair = s.pair ∧ (answer s v .refuse).commits = s.commits := by
  cases hc : current s v <;> simp [answer, hc, h, close]

theorem wholeCommitOrNothing (s : State) (v : Save) (r : Reply) :
    ((answer s v r).pair = s.pair ∧ (answer s v r).commits = s.commits) ∨
    ((answer s v r).pair = ⟨v.resource, v.key.or s.pair.key⟩ ∧
      (answer s v r).commits = (commit s v).commits) := by
  cases hc : current s v with
  | false => exact .inl (staleAnswerIsInert s v r hc)
  | true =>
    cases r with
    | reject => exact .inl (rejectionIsInert s v)
    | accept | offline => right; simp [answer, hc, close, commit]
    | refuse =>
      cases hk : v.key with
      | some k => exact .inl (refusedKeyIsInert s v (by simp [hk]))
      | none => right; simp [answer, hc, hk, close, commit]

theorem anyLaterChoiceWins (s : State) (v : Save) (r : Reply)
    (h : v.wanted = false ∨ s.newest ≠ some v.id ∨ s.service ≠ v.service ∨ s.version ≠ v.version
      ∨ s.pair.resource ≠ v.base.resource) : (answer s v r).pair = s.pair := by
  apply (staleAnswerIsInert s v r _).1
  simp only [current]
  rcases h with h | h | h | h | h <;> simp [h]

theorem atMostOneAnnouncement (s : State) (v : Save) (r : Reply) :
    (answer s v r).commits = s.commits ∨
      (answer s v r).commits = (answer s v r).pair :: s.commits := by
  rcases wholeCommitOrNothing s v r with h | h
  · exact .inl h.2
  · rw [h.1, h.2]
    simp only [commit]
    split <;> simp

-- What a trace can contain, numbered as cases.py writes it.
def start (s : State) (i shape : Nat) : State :=
  let key := if shape = 1 then none else some i
  let resource := if shape = 2 then s.pair.resource else i
  let v : Save := ⟨i, resource, key, s.pair, s.version, s.service, true⟩
  if key.isNone && s.pair.key.isNone then { s with newest := none }
  else { s with newest := some i, open_ := fun x => if x = i then some v else s.open_ x }

def unwant (s : State) (i : Nat) : State :=
  { s with open_ := fun x => if x = i then (s.open_ x).map ({ · with wanted := false }) else s.open_ x }

inductive Event where
  | start (i : Nat) | answer (i : Nat) (r : Reply) | unwant (i : Nat)
  | service | replace | remove | resource

def step (shape : Nat → Nat) (s : State) : Event → State
  | .start i => start s i (shape i)
  | .answer i r => match s.open_ i with | some v => answer s v r | none => s
  | .unwant i => unwant s i
  | .service => { s with service := 1 }
  | .replace => { s with pair := { s.pair with key := some 2 }, version := s.version + 1 }
  | .remove => { s with pair := { s.pair with key := none }, version := s.version + 1, newest := none }
  | .resource => { s with pair := { s.pair with resource := 2 } }

def initial : State := { pair := ⟨3, some 3⟩ }

def run (a b : Nat) (events : List Event) : Nat × Option Nat × Nat :=
  let s := events.foldl (step fun i => if i = 0 then a else b) initial
  (s.pair.resource, s.pair.key, s.commits.length)

-- Control: an old completion stored without looking at what changed since.
def answerLate (s : State) (v : Save) : State := close (commit s v) v.id none
theorem controlOldCompletion :
    let s := step (fun _ => 0) (step (fun _ => 0) initial (.start 0)) .service
    (answerLate s ⟨0, 0, some 0, initial.pair, 0, 0, true⟩).pair ≠ s.pair := by decide

-- Control: 0.3.5 stored the resource when its field lost focus.
def loseFocus (s : State) (v : Save) : State := { s with pair := { s.pair with resource := v.resource } }
theorem controlFocusChange :
    let v : Save := ⟨0, 0, some 0, initial.pair, 0, 0, true⟩
    let s := loseFocus initial v
    (answer s v .reject).pair ≠ initial.pair ∧ (answer s v .reject).pair ≠ ⟨v.resource, v.key⟩ := by decide

end Saves
