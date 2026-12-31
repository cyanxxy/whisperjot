import Recovery
namespace Drain

inductive Trigger where
  | launch | networkRestored | apiKeyChanged | transcriptionConfigChanged
  deriving DecidableEq

inductive Code where
  | network | timeout | rate_limit | local_model | quota | auth | model | other
  deriving DecidableEq

def order : List Trigger := [.launch, .networkRestored, .apiKeyChanged, .transcriptionConfigChanged]
def plan (pending : List Trigger) := order.filter (pending.contains ·)

theorem eachTrigger (pending : List Trigger) (t : Trigger) :
    t ∈ plan pending ↔ t ∈ pending := by
  cases t <;> simp [plan, order]

theorem oncePerSnapshot (pending : List Trigger) : (plan pending).Nodup := by
  exact List.Pairwise.sublist (List.filter_sublist) (show order.Nodup by decide)

theorem deterministic (a b : List Trigger) (same : ∀ t, t ∈ a ↔ t ∈ b) :
    plan a = plan b := by
  have eq : (a.contains ·) = (b.contains ·) := by
    funext t
    apply Bool.eq_iff_iff.mpr
    simp [same]
  unfold plan
  rw [eq]

def liftQuota (t : Trigger) := t == .launch || t == .apiKeyChanged

def failedCode (t : Trigger) : Code → Bool
  | .network | .timeout | .rate_limit | .local_model => true
  | .auth | .quota => liftQuota t
  | .model => t == .apiKeyChanged || t == .transcriptionConfigChanged
  | .other => false

inductive Status where
  | queued | manual | failed (code : Code) | settled

def selected (t : Trigger) (newDay : Bool) : Status → Bool
  | .queued => true
  | .failed .quota => liftQuota t || newDay
  | .failed code => failedCode t code
  | _ => false

theorem quotaDay (t : Trigger) (day : Bool) :
    selected t day (.failed .quota) ↔ day ∨ t = .launch ∨ t = .apiKeyChanged := by
  simp [selected, liftQuota]; grind

theorem modelRepair (t : Trigger) (day : Bool) :
    selected t day (.failed .model) ↔ t = .apiKeyChanged ∨ t = .transcriptionConfigChanged := by
  simp [selected, failedCode]

inductive Prior where
  | fresh | connection (epoch : Nat) | other

def another (t : Trigger) (now : Nat) : Prior → Bool
  | .fresh => true
  | .connection earlier => (t == .launch || t == .networkRestored) && earlier != now
  | .other => false

theorem reconnectOnly (t : Trigger) (now : Nat) (prior : Prior) (attempted : prior ≠ .fresh) :
    another t now prior ↔ (t = .launch ∨ t = .networkRestored) ∧
      ∃ old, prior = .connection old ∧ old ≠ now := by
  cases prior <;> simp_all [another]

-- The first attempt starts the clock. Missing firstRetryAt corresponds
-- to age zero, irrespective of how long the recording itself waited.
structure Row where
  status : Status
  sameID : Bool
  attempts : Nat
  age : Nat
  words : Bool
  audio : Bool
  saved : Option Nat

inductive Action where
  | skip | surface | missing | exhausted | send
  deriving DecidableEq

def decideRow (t : Trigger) (day : Bool) (provider : Nat) (r : Row) : Action :=
  if !r.sameID || r.attempts ≥ 5 || !selected t day r.status then .skip
  else if r.words then .surface
  else if !r.audio then .missing
  else if !Recovery.matchesProvider r.saved provider then .skip
  else if r.age ≥ 86400 then .exhausted
  else .send

theorem sendExactly (t : Trigger) (day : Bool) (p : Nat) (r : Row) :
    decideRow t day p r = .send ↔
      r.sameID ∧ r.attempts < 5 ∧ selected t day r.status ∧ r.words = false ∧ r.audio ∧
      Recovery.matchesProvider r.saved p ∧ r.age < 86400 := by
  unfold decideRow; grind

theorem manualOnly (t : Trigger) (day : Bool) (p : Nat) (r : Row)
    (manual : r.status = .manual ∨ r.status = .failed .other ∨ r.status = .settled) :
    decideRow t day p r = .skip := by
  rcases manual with h | h | h <;> simp [decideRow, h, selected, failedCode]

theorem recoverBeforeAudio (t : Trigger) (day : Bool) (p : Nat) (r : Row)
    (admit : r.sameID ∧ r.attempts < 5 ∧ selected t day r.status) (text : r.words) :
    decideRow t day p r = .surface := by unfold decideRow; grind

theorem noRedirect (t u : Trigger) (p q : Nat) (r : Row) (d e : Bool)
    (a : decideRow t d p r = .send) (b : decideRow u e q r = .send) :
    p = q ∨ r.saved = none := by
  rw [sendExactly] at a b
  apply Recovery.providerIsolation <;> grind

-- A stalled local runtime can prevent a model-repair pass from reaching
-- a row. Deferral affects only the model code. The actual trigger still
-- governs connection generations and quotas.
def forRow (t : Trigger) (full owed : Bool) : Status → Trigger
  | .failed .model => if full && owed then .transcriptionConfigChanged else t
  | _ => t

def afterPass (owed : Nat → Bool) (provider : Nat) (t : Trigger)
    (full stalled pending : Bool) (p : Nat) : Bool :=
  if p != provider then owed p
  else (owed p && (!full || stalled)) ||
    (stalled && (pending || (full && failedCode t .model)))

theorem repairDoesNotTravel (owed : Nat → Bool) (a b : Nat) (t : Trigger)
    (full stalled pending : Bool) (different : a ≠ b) :
    afterPass owed a t full stalled pending b = owed b := by
  simp [afterPass, Ne.symm different]

theorem catchUpKeepsRepair (owed : Nat → Bool) (p : Nat) (t : Trigger)
    (stalled pending : Bool) (s : Status) (waiting : owed p) :
    forRow t false (owed p) s = t ∧ afterPass owed p t false stalled pending p := by
  simp [afterPass, waiting]
  cases s <;> simp [forRow] <;> split <;> simp_all

theorem nextPassOnly (owed : Nat → Bool) (p : Nat) (t : Trigger) (pending : Bool) :
    afterPass owed p t true false pending p = false := by simp [afterPass]

theorem stallKeepsRepair (owed : Nat → Bool) (p : Nat) (t : Trigger) (pending : Bool) :
    afterPass owed p t true true pending p ↔ owed p ∨ pending ∨ failedCode t .model := by
  simp [afterPass]

theorem repairAppliesOnlyToModel (t : Trigger) (full owed : Bool) (s : Status)
    (other : s ≠ .failed .model) : forRow t full owed s = t := by
  unfold forRow
  split <;> simp_all

theorem repairedSend (t : Trigger) (day : Bool) (p : Nat) (r : Row)
    (model : r.status = .failed .model) :
    decideRow (forRow t true true r.status) day p r = .send ↔
      r.sameID ∧ r.attempts < 5 ∧ r.words = false ∧ r.audio ∧
      Recovery.matchesProvider r.saved p ∧ r.age < 86400 := by
  simp [sendExactly, model, forRow, selected, failedCode]

inductive Error where
  | offline | network | timeout | localModel | rateLimitedTransient | auth | rateLimitedDaily
  | accountAction | retryManually | modelUnavailable | badRequest | safetyBlocked | emptyTranscript | untranscribedSpeech
  | noSpeech | audioUnreadable | unexpected

inductive Disposition where
  | offline | transient | throttled | accountWall | configWall | permanent

def classify (online : Bool) : Error → Disposition
  | .offline => .offline
  | .network | .timeout => if online then .transient else .offline
  | .localModel => .transient
  | .rateLimitedTransient => .throttled
  | .auth | .rateLimitedDaily | .accountAction => .accountWall
  | .modelUnavailable => .configWall
  | _ => .permanent

-- Only transient faults and successful-but-useless answers cost an attempt.
def charge (online : Bool) (e : Error) : Bool :=
  match classify online e with
  | .transient => true
  | .permanent => match e with
    | .emptyTranscript | .untranscribedSpeech => true
    | _ => false
  | _ => false

theorem chargeExactly (online : Bool) (e : Error) :
    charge online e ↔ e = .localModel ∨ e = .emptyTranscript ∨ e = .untranscribedSpeech ∨
      (online ∧ (e = .timeout ∨ e = .network)) := by
  cases e <;> cases online <;> simp [charge, classify]

-- A single automatic budget, with successful persistence and no manual
-- reset. Count charged attempts, not HTTP calls or account-wide failures.
structure Attempt where
  online : Bool
  error : Error
  age : Nat

def spent (used : Nat) : List Attempt → Nat
  | [] => used
  | a :: xs =>
    if used ≥ 5 || a.age ≥ 86400 then used
    else spent (if charge a.online a.error then used + 1 else used) xs

theorem budget (used : Nat) (xs : List Attempt) (valid : used ≤ 5) :
    used ≤ spent used xs ∧ spent used xs ≤ 5 := by
  induction xs generalizing used with
  | nil => simp [spent, valid]
  | cons a xs ih =>
    rw [spent]; split
    · simp [valid]
    · split
      · have := ih (used + 1) (by grind)
        omega
      · exact ih used valid

theorem nonCharging (xs : List Attempt) (used : Nat)
    (free : ∀ a ∈ xs, charge a.online a.error = false) : spent used xs = used := by
  induction xs with
  | nil => rfl
  | cons a xs ih => simp_all [spent]

theorem exhaustionStable (used : Nat) (xs ys : List Attempt)
    (full : spent used xs = 5) : spent used (xs ++ ys) = 5 := by
  induction xs generalizing used with
  | nil => cases ys <;> simp_all [spent]
  | cons a xs ih =>
    rw [spent] at full
    rw [List.cons_append, spent]
    split at full <;> simp_all <;> grind

end Drain
