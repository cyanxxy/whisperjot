import Session
open Session

namespace Delivery

inductive Source where
  | live | batch

inductive Reply where
  | words (source : Source) (partialResult : Bool)
  | failed (reason : Failure)
  | queued | silent

-- The stream has already checked transport completion. A SMART clear is
-- separate from missing text. Only a plausible final reaches the speech gate.
inductive Live where
  | off | unusable | cleared | final (plausible speech : Bool)

-- Ordinary live finals pass through LiveOutcomeRecorder. SMART clear is
-- a separate transport verdict and never inferred from an empty string.
def reconcile (frames bytes : Nat) (empty plausible speech : Bool) : Live :=
  if bytes = frames * 2 && !empty then .final plausible speech else .unusable

def useBatch : Live → Bool
  | .off | .unusable | .final false _ => true
  | _ => false

def resolve (live : Live) (batch : Reply) : Reply :=
  match live with
  | .cleared => .failed .validation
  | .final true true => .words .live false
  | .final true false => .silent
  | _ => batch

theorem wholeAudio (frames bytes : Nat) (empty plausible speech : Bool) :
    useBatch (reconcile frames bytes empty plausible speech) = false ↔
      bytes = frames * 2 ∧ empty = false ∧ plausible = true := by
  unfold reconcile
  split <;> cases plausible <;> simp_all [useBatch] <;> grind

theorem fallback (live : Live) (batch : Reply) (required : useBatch live) :
    resolve live batch = batch := by
  cases live <;> simp_all [useBatch, resolve] <;> split <;> simp_all

theorem independent (live : Live) (a b : Reply) (finished : useBatch live = false) :
    resolve live a = resolve live b := by
  cases live <;> simp_all [useBatch, resolve] <;> split <;> simp_all

def event : Reply → Event
  | .words .. => .transcriptReady
  | .failed f => .transcriptFailed f
  | .queued => .queuedForRetry
  | .silent => .silenceOnly

theorem clearedSafe (batch : Reply) :
    useBatch .cleared = false ∧
    step .transcribing (event (resolve .cleared batch)) = some (.failed .validation) :=
  ⟨rfl, rfl⟩

theorem speechRequired (batch : Reply) :
    step .transcribing (event (resolve (.final true false) batch)) = some (.done .silent) := rfl

/- A silence verdict answers the delivery question. A conflicting
   recognizer result changes only the decision to keep the recording. -/
inductive Recording where
  | ordinary | discard | manual
  deriving DecidableEq

def storage (live : Live) (batch : Reply) : Recording :=
  match live, resolve live batch with
  | .final true false, .silent => .manual
  | _, .silent => .discard
  | _, _ => .ordinary

theorem disputedKept (batch : Reply) :
    storage (.final true false) batch = .manual ∧
    useBatch (.final true false) = false := ⟨rfl, rfl⟩

theorem discardRequiresNoConflict (live : Live) (batch : Reply)
    (discarded : storage live batch = .discard) :
    useBatch live ∧ resolve live batch = .silent := by
  cases live with
  | final plausible speech =>
    cases plausible <;> cases speech <;> cases batch <;> simp [storage, useBatch, resolve] at *
  | _ => cases batch <;> simp [storage, useBatch, resolve] at *

inductive Warning where
  | model | mic
  deriving DecidableEq

def warning (gap : Bool) : Reply → Option Warning
  | .words _ true => some .model
  | .words _ false => if gap then some .mic else none
  | _ => none

-- Generation is the ordinal of an accepted begin, standing for a fresh UUID.
-- Local input can advance the reducer. Callbacks carry their original tag.
structure Owner where
  generation : Nat
  state : State

inductive Input where
  | localEvent (e : Event)
  | callback (tag : Nat) (answer : Reply)

def advance (o : Owner) : Input → Owner
  | .localEvent e =>
    match step o.state e with
    | none => o
    | some s => ⟨o.generation + start s, s⟩
  | .callback tag a =>
    if tag = o.generation then ⟨tag, (step o.state (event a)).getD o.state⟩ else o

def submit (o : Owner) (tag : Nat) (a : Reply) (gap : Bool) : Bool :=
  match (advance o (.callback tag a)).state, o.state with
  | .inserting, .transcribing => (warning gap a).isNone
  | _, _ => false

/-- Permission to auto-submit requires ownership, the right phase, a full
    transcript and intact capture. A duplicate after insertion cannot submit. -/
theorem submitExactly (o : Owner) (tag : Nat) (a : Reply) (gap : Bool) :
    submit o tag a gap = true ↔ tag = o.generation ∧ o.state = .transcribing ∧
      (∃ src, a = .words src false) ∧ gap = false := by
  obtain ⟨g,s⟩ := o
  simp only [submit, advance]
  by_cases h : tag = g
  · subst tag
    cases s <;> cases a <;> simp [event, step, warning]
    rename_i src short
    cases short <;> cases gap <;> simp
  · cases s <;> simp [h]

theorem callbackGate (o : Owner) (tag : Nat) (a : Reply) (fresh : o.state ≠ .inserting) :
    (advance o (.callback tag a)).state = .inserting ↔
      tag = o.generation ∧ o.state = .transcribing ∧ ∃ src p, a = .words src p := by
  simp only [advance]
  split
  · cases h : step o.state (event a) with
    | none =>
      have denied := mt (insertionGate o.state (event a)).mpr (by simp [h])
      cases a <;> simp_all [event]
    | some s =>
      have gate := insertionGate o.state (event a)
      rw [h] at gate
      cases a <;> simp_all [event]
  · simp_all

theorem monotone (o : Owner) (i : Input) : o.generation ≤ (advance o i).generation := by
  cases i <;> simp only [advance] <;> split <;> simp_all

def keep (old : Nat) : Input → Bool
  | .callback tag _ => tag != old
  | _ => true

/-- Deleting all callbacks from one retired session preserves the exact
    current state, even across arbitrarily many cancellations and restarts. -/
theorem eraseRetired (o : Owner) (old : Nat) (past : old < o.generation) (xs : List Input) :
    xs.foldl advance o = (xs.filter (keep old)).foldl advance o := by
  induction xs generalizing o with
  | nil => rfl
  | cons i xs ih =>
    have later := ih (advance o i) (Nat.lt_of_lt_of_le past (monotone o i))
    rw [List.filter_cons, List.foldl_cons]
    split
    · exact later
    · cases i <;> simp_all [keep, advance, Nat.ne_of_lt past]

theorem restartIsolates (o : Owner) (ended : terminal o.state = true) (xs : List Input) :
    let next := advance o (.localEvent .hotkeyBegin)
    next.state = .warming ∧
    xs.foldl advance next = (xs.filter (keep o.generation)).foldl advance next := by
  have restarted : advance o (.localEvent .hotkeyBegin) = ⟨o.generation + 1, .warming⟩ := by
    rw [advance, terminalStep _ _ ended]
    rfl
  simp only [restarted]
  exact ⟨trivial, eraseRetired _ _ (Nat.lt_succ_self _) _⟩

end Delivery

namespace Feedback

inductive Problem where
  | clear | auth | modelAccess

def remember (old : Problem) : State → Problem
  | .failed .auth => .auth
  | .failed .modelAccess => .modelAccess
  | .done .inserted | .done .copiedToClipboard | .done .awaitingChip
  | .done .heldForSecureField => .clear
  | _ => old

inductive Receipt where
  | rest | listening (locked : Bool) | processing
  | inserted | interrupted | copied | secure | queued | silent
  | error (reason : Failure)

def present : State → Receipt
  | .idle | .cancelled => .rest
  | .warming => .listening false
  | .recording locked => .listening locked
  | .finalizing | .transcribing | .inserting => .processing
  | .failed reason => .error reason
  | .done .inserted => .inserted
  | .done .awaitingChip => .interrupted
  | .done .copiedToClipboard => .copied
  | .done .heldForSecureField => .secure
  | .done .queuedForRetry => .queued
  | .done .silent => .silent

/-- A new insertion receipt is possible only for the insertion verdict.
    In particular a secure hold or clipboard copy cannot claim insertion. -/
theorem insertionReceipt (s : State) (e : Event) :
    (step s e).map present = some .inserted ↔ s = .inserting ∧ e = .inserted := by
  unfold step
  split <;> simp_all [present] <;> grind

/-- All four insertion outcomes are observable and distinct, including
    failed clipboard delivery and secure input. -/
theorem deliveryReceipts (e : Event) :
    (step .inserting e).map present =
      match e with
      | .inserted => some .inserted
      | .frontmostChangedAwaitingChip => some .interrupted
      | .insertionFellBackToClipboard => some .copied
      | .insertionBlockedSecure => some .secure
      | _ => none := by
  cases e <;> rfl

theorem errorReceipt (s : State) (f : Failure) :
    present s = .error f ↔ s = .failed f := by
  cases s <;> simp [present] <;> split <;> simp_all

/-- Only confirmed transcription clears an existing problem. -/
theorem clearGate (old : Problem) (problem : old ≠ .clear) (s : State) :
    remember old s = .clear ↔ s = .done .inserted ∨ s = .done .copiedToClipboard ∨
      s = .done .awaitingChip ∨ s = .done .heldForSecureField := by
  unfold remember
  split <;> simp_all

def history (old : Problem) (s : State) : List Event → Problem
  | [] => old
  | e :: es =>
    match step s e with
    | none => history old s es
    | some next => history (remember old next) next es

/-- Restarts, cancellations, queued audio, silence and unrelated errors
    cannot lose the previous diagnosis between key or service changes. -/
theorem persistent (old : Problem) (s : State) (es : List Event)
    (neutral : ∀ e ∈ es, e ≠ .inserted ∧ e ≠ .insertionFellBackToClipboard ∧
      e ≠ .frontmostChangedAwaitingChip ∧ e ≠ .insertionBlockedSecure ∧
      e ≠ .transcriptFailed .auth ∧ e ≠ .transcriptFailed .modelAccess ∧
      e ≠ .engineFailed .auth ∧ e ≠ .engineFailed .modelAccess) :
    history old s es = old := by
  induction es generalizing s with
  | nil => rfl
  | cons e es ih =>
    simp only [List.forall_mem_cons] at neutral
    rw [history]
    split
    · exact ih s neutral.2
    · rename_i next moved
      have unchanged : remember old next = old := by
        unfold step at moved
        split at moved <;> cases moved <;> simp_all [remember] <;> split <;> grind
      rw [unchanged]
      exact ih next neutral.2

/-- A failure, queue decision or silence goes straight to its own feedback.
    Words first go through processing, never a premature success badge. -/
theorem replyReceipt (answer : Delivery.Reply) :
    (step .transcribing (Delivery.event answer)).map present =
      some (match answer with
        | .words .. => .processing
        | .queued => .queued
        | .silent => .silent
        | .failed f => .error f) := by
  cases answer <;> rfl

end Feedback

namespace Delivery

-- Track one particular request across an arbitrary number of later starts.
-- A future generation can still acquire permission. For the current one,
-- the opportunity closes on entry to insertion or any terminal state.
def opportunity (tag : Nat) (o : Owner) : Nat :=
  if o.generation < tag then 1
  else if tag = o.generation then pending o.state else 0

def grants (tag : Nat) (o : Owner) : Input → Nat
  | .localEvent _ => 0
  | .callback id a => if id = tag ∧ submit o id a false then 1 else 0

theorem opportunityStep (tag : Nat) (o : Owner) (i : Input) :
    grants tag o i + opportunity tag (advance o i) ≤ opportunity tag o := by
  cases i with
  | localEvent e =>
    simp only [grants, advance, Nat.zero_add]
    split
    · exact Nat.le_refl _
    · rename_i s h
      have stepBound := insertionStep h
      have unit : pending s ≤ 1 := by cases s <;> simp [pending]
      simp only [opportunity]
      grind
  | callback id a =>
    by_cases same : id = o.generation
    · subst id
      by_cases active : o.state = .transcribing
      · cases a <;> simp [grants, submitExactly, opportunity, advance, active, event, step, pending] <;> grind
      · have denied : submit o o.generation a false ≠ true := by simp [submitExactly, active]
        simp only [grants, denied, advance, opportunity, ↓reduceIte]
        cases h : step o.state (event a) with
        | none => simp
        | some s =>
          have bound := insertionStep h
          have noStart : start s = 0 := by
            unfold step at h
            split at h <;> cases h <;> simp [start] <;> cases a <;> contradiction
          simp only [Option.getD_some]
          grind
    · simp [grants, submitExactly, same, advance]

def grantCount (tag : Nat) (o : Owner) : List Input → Nat
  | [] => 0
  | i :: xs => grants tag o i + grantCount tag (advance o i) xs

theorem grantBound (tag : Nat) (o : Owner) (xs : List Input) :
    grantCount tag o xs ≤ opportunity tag o := by
  induction xs generalizing o with
  | nil => simp [grantCount]
  | cons i xs ih =>
    have now := opportunityStep tag o i
    have later := ih (advance o i)
    rw [grantCount]
    omega

/-- Count a grant even if a later capture check will inhibit Return. -/
theorem oneGrantPerSession (tag : Nat) (o : Owner) (xs : List Input) :
    grantCount tag o xs ≤ 1 := by
  apply Nat.le_trans (grantBound tag o xs)
  unfold opportunity
  have unit : pending o.state ≤ 1 := by cases o.state <;> simp [pending]
  grind

theorem cancelRevokes (o : Owner) (allowed : canCancel o.state) (xs : List Input) :
    grantCount o.generation (advance o (.localEvent .cancel)) xs = 0 := by
  apply Nat.eq_zero_of_le_zero
  have bound := grantBound o.generation (advance o (.localEvent .cancel)) xs
  simpa [advance, cancelBoundary, allowed, opportunity, start, pending] using bound

end Delivery
