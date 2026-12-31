namespace Corrections

-- ServiceCorrections. Two services are enough to tell "this one" from any other.
inductive Service where | a | b deriving DecidableEq
inductive Problem where | auth | model deriving DecidableEq
inductive Change where | credential (s : Service) | configuration (s : Service) | other
inductive Drain where | config | key deriving DecidableEq

structure Snapshot where
  service : Option Service
  configuration : Nat
  ready : Option Bool
  deriving DecidableEq

-- Owed fixes: 0 a switch, 1 a model, 2 a credential.
structure State where
  last : Snapshot
  owed : Service → Option Nat := fun _ => none
  parked : Service → Option Problem := fun _ => none
  problem : Option Problem

def set (f : Service → Option α) (s : Service) (v : Option α) : Service → Option α :=
  fun x => if x = s then v else f x

def owe (f : Service → Option Nat) (s : Service) (n : Nat) :=
  set f s (some (max n ((f s).getD 0)))

def switched (s : State) (now : Snapshot) : State :=
  if now.service = s.last.service then s else
    let parked := match s.last.service with | some x => set s.parked x s.problem | none => s.parked
    match now.service with
    | none => { s with parked, problem := none }
    | some y => { s with parked := set parked y none, problem := parked y, owed := owe s.owed y 0 }

def noted (s : State) (before now : Snapshot) : Change → State
  | .credential x => { s with owed := owe s.owed x 2 }
  | .configuration x =>
      if now.service = some x ∧ now = before ∧ now.ready = some true then s
      else { s with owed := owe s.owed x 1 }
  | .other => s

def cleared (p : Option Problem) : Nat → Option Problem
  | 0 => p
  | 1 => if p = some .model then none else p
  | _ => none

def settle (s : State) (now : Snapshot) : State × Option Drain :=
  match now.service, now.ready with
  | some x, some true =>
      match s.owed x with
      | none => (s, none)
      | some n => ({ s with owed := set s.owed x none, problem := cleared s.problem n },
                   if (cleared s.problem n).isSome then none else some (if n ≥ 2 then .key else .config))
  | _, _ => (s, none)

def step (s : State) (c : Change) (now : Snapshot) : State × Option Drain :=
  let r := settle (noted (switched s now) s.last now c) now
  ({ r.1 with last := now }, r.2)

def concerns : Change → Service → Bool
  | .credential x, y | .configuration x, y => x = y
  | .other, _ => false

theorem unreadyNeverDrains (s : State) (c : Change) (now : Snapshot) (h : now.ready ≠ some true) :
    (step s c now).2 = none := by
  cases hs : now.service <;> cases hr : now.ready <;> simp_all [step, settle]

theorem noServiceNeverDrains (s : State) (c : Change) (now : Snapshot) (h : now.service = none) :
    (step s c now).2 = none := by simp [step, settle, h]

theorem unrelatedIsInert (s : State) (c : Change) (now : Snapshot) (x : Service)
    (same : now.service = s.last.service) (chosen : now.service = some x)
    (other : concerns c x = false) (none_ : s.owed x = none) :
    (step s c now).2 = none ∧ (step s c now).1.problem = s.problem := by
  have sw : switched s now = s := by simp [switched, same]
  have kept : (noted s s.last now c).owed x = none ∧ (noted s s.last now c).problem = s.problem := by
    cases c with
    | other => exact ⟨none_, rfl⟩
    | credential y =>
      have : x ≠ y := by rintro rfl; simp [concerns] at other
      simp [noted, owe, set, this, none_]
    | configuration y =>
      have : x ≠ y := by rintro rfl; simp [concerns] at other
      simp only [noted]
      split <;> simp [owe, set, this, none_]
  simp only [step, sw]
  cases hr : now.ready with
  | none => simp [settle, hr, chosen, kept]
  | some r => cases r <;> simp [settle, hr, chosen, kept]

theorem fixFiresOnce (s : State) (c : Change) (now : Snapshot) (x : Service)
    (chosen : now.service = some x) (ready : now.ready = some true) :
    (step s c now).1.owed x = none := by
  simp only [step, settle, chosen, ready]
  split <;> simp_all [set]

theorem repeatIsQuiet (s : State) (c : Change) (now : Snapshot) (x : Service)
    (chosen : now.service = some x) (ready : now.ready = some true) :
    (step (step s c now).1 (.configuration x) now).2 = none := by
  have owed := fixFiresOnce s c now x chosen ready
  have last : (step s c now).1.last = now := rfl
  generalize step s c now = r at owed last
  simp [step, switched, noted, settle, last, chosen, ready, owed]

theorem credentialForTheReadyServiceFires (s : State) (now : Snapshot) (x : Service)
    (chosen : now.service = some x) (ready : now.ready = some true) :
    (step s (.credential x) now).2 = some .key ∧ (step s (.credential x) now).1.problem = none := by
  have two : ∀ n, 2 ≤ max 2 n := fun n => Nat.le_max_left 2 n
  have clear : ∀ p n, cleared p (max 2 n) = none := by
    intro p n
    have := two n
    match h : max 2 n with
    | 0 | 1 => omega
    | _ + 2 => rfl
  simp [step, settle, noted, chosen, ready, owe, set, clear, Nat.le_max_left]

-- Looking at another service and returning fixes nothing that was broken.
theorem awayAndBackKeepsTheError (s : State) (away back : Snapshot)
    (first : s.last.service = some .a) (there : away.service = some .b) (home : back.service = some .a)
    (none_ : s.owed .a = none) :
    (step (step s .other away).1 .other back).1.problem = s.problem := by
  cases ha : away.ready with
  | none => cases hb : back.ready with
    | none => simp [step, switched, noted, settle, set, owe, *]
    | some r => cases r <;> simp [step, switched, noted, settle, set, owe, cleared, *]
  | some q => cases q <;> (cases hb : back.ready with
    | none => simp [step, switched, noted, settle, set, owe, *] <;> split <;>
        simp_all [step, switched, noted, settle, set, owe]
    | some r => cases r <;> simp [step, switched, noted, settle, set, owe, cleared, *] <;> split <;>
        simp_all [step, switched, noted, settle, set, owe, cleared])

-- No new model or credential has authorized a second attempt.
theorem returnToBrokenServiceDoesNotDrain (s : State) (now : Snapshot) (p : Problem)
    (away : s.last.service = some .a) (chosen : now.service = some .b)
    (broken : s.parked .b = some p) (none_ : s.owed .b = none) (ready : now.ready = some true) :
    (step s .other now).2 = none := by
  simp [step, switched, noted, settle, set, owe, cleared, *]

theorem switchToHealthyServiceDrains (s : State) (now : Snapshot)
    (away : s.last.service = some .a) (chosen : now.service = some .b)
    (ready : now.ready = some true) (clean : s.parked .b = none) (none_ : s.owed .b = none) :
    (step s .other now).2 = some .config := by
  simp [step, switched, noted, settle, set, owe, cleared, *]

-- A reply updates only its request's diagnosis, never retry permission.
def reply (s : State) (target : Service) (sameConfig sameKey : Bool) (outcome : Option Problem) : State :=
  if sameConfig && sameKey then
    if s.last.service = some target then { s with problem := outcome }
    else { s with parked := set s.parked target outcome }
  else s

theorem obsoleteReply (s : State) (target : Service) (c k : Bool) (outcome : Option Problem)
    (stale : c = false ∨ k = false) : reply s target c k outcome = s := by
  rcases stale with a | b <;> simp [reply, *]

theorem foreignReplyPreservesError (s : State) (target : Service) (c k : Bool) (outcome : Option Problem)
    (away : s.last.service ≠ some target) :
    (reply s target c k outcome).problem = s.problem := by
  simp [reply, away] <;> split <;> simp

theorem matchingReplyIsParked (s : State) (target : Service) (outcome : Option Problem)
    (away : s.last.service ≠ some target) :
    (reply s target true true outcome).parked target = outcome := by
  simp [reply, away, set]

theorem repliesNeverOweADrain (s : State) (target : Service) (c k : Bool) (outcome : Option Problem) :
    (reply s target c k outcome).owed = s.owed := by
  by_cases selected : s.last.service = some target <;> cases c <;> cases k <;> simp [reply, selected]

-- Both retry paths and initial recovery report service evidence.
-- Reading an already saved transcript or hitting a transient failure
-- supplies no evidence about the user's credentials or model.
inductive Response where
  | words | rejected (p : Problem) | other

def report (s : State) (target : Service) (c k : Bool) : Response → State
  | .words => reply s target c k none
  | .rejected p => reply s target c k (some p)
  | .other => s

-- The live selection can move ahead of its queued settings callback.
def mayDispatch (s : State) (selected : Option Service) (target : Service) : Bool :=
  if selected ≠ some target then false
  else if s.last.service = some target then s.problem.isNone else (s.parked target).isNone

theorem unselectedNeverDispatches (s : State) (selected : Option Service) (target : Service)
    (away : selected ≠ some target) : mayDispatch s selected target = false := by
  simp [mayDispatch, away]

theorem firstRefusalBlocksPendingTrigger (s : State) (target : Service) (p : Problem) :
    mayDispatch (report s target true true (.rejected p)) (some target) target = false := by
  by_cases chosen : s.last.service = some target <;> simp [mayDispatch, report, reply, chosen, set]

theorem successfulExplicitRetryLiftsWall (s : State) (target : Service) :
    mayDispatch (report s target true true .words) (some target) target = true := by
  by_cases chosen : s.last.service = some target <;> simp [mayDispatch, report, reply, chosen, set]

theorem otherResponsesPreserveDiagnosis (s : State) (target : Service) (c k : Bool) :
    report s target c k .other = s := by rfl

theorem modelAloneCannotRepairAuth (s : State) (now : Snapshot) (target : Service)
    (chosen : now.service = some target) (same : s.last.service = some target)
    (ready : now.ready = some true) (broken : s.problem = some .auth) (noKey : s.owed target = none) :
    (step s (.configuration target) now).2 = none ∧
    (step s (.configuration target) now).1.problem = some .auth := by
  by_cases unchanged : now = s.last
  · subst now
    simp [step, switched, noted, settle, *]
  · simp [step, switched, noted, settle, set, owe, cleared, *]

-- Negative control for the old queue, which only reported success.
theorem controlSilentRefusal :
    let clean : State := { last := ⟨some .a, 0, some true⟩, problem := none }
    mayDispatch clean (some .a) .a ≠
      mayDispatch (report clean .a true true (.rejected .auth)) (some .a) .a := by decide

-- 0.3.5: any key notification cleared the error if the chosen key existed.
def anyKeyClears (s : State) (now : Snapshot) := if now.ready = some true then none else s.problem
theorem controlUnrelatedKey :
    anyKeyClears ⟨⟨some .a, 0, some true⟩, fun _ => none, fun _ => none, some .auth⟩ ⟨some .a, 0, some true⟩
      ≠ some .auth := by decide

def service : Nat → Option Service | 0 => some .a | 1 => some .b | _ => none
def snapshot (s c r : Nat) : Snapshot :=
  ⟨service s, c, match r with | 0 => some false | 1 => some true | _ => none⟩
def change : Nat → Change
  | 0 => .credential .a | 1 => .credential .b | 2 => .configuration .a | 3 => .configuration .b | _ => .other
def problem : Nat → Option Problem | 1 => some .auth | 2 => some .model | _ => none
def drain : Option Drain → Nat | none => 0 | some .config => 1 | some .key => 2
def held : Option Problem → Nat | none => 0 | some .auth => 1 | some .model => 2

def replay (s : State) : List (Nat × Nat × Nat × Nat) → List Nat × Nat
  | [] => ([], held s.problem)
  | (c, a, b, r) :: rest =>
      let next := step s (change c) (snapshot a b r)
      let tail := replay next.1 rest
      (drain next.2 :: tail.1, tail.2)

def begin (s c r p : Nat) : State := { last := snapshot s c r, problem := problem p }

def replayReply (selected target old outcome c k : Nat) : Nat × Nat :=
  let who := if target = 0 then Service.a else .b
  let next := reply (begin selected 0 1 old) who (c == 1) (k == 1) (problem outcome)
  (held next.problem, held (next.parked who))

end Corrections
