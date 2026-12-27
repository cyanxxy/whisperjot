/-
The pure session reducer. Events are ordered as delivered to one session.
Theorems concern state changes, not persistence or external effects.
Lean 4.37.1, Theorem Proving in Lean 4, "Induction and Recursion",
checked 2026-12-27.
-/
namespace Session

inductive Failure where
  | audio | noMicrophone | noAudio | network | auth | modelAccess | badRequest
  | rateLimited | quotaExhausted | timeout | localModel | validation | safetyBlocked | storage
  deriving DecidableEq

inductive Outcome where
  | inserted | awaitingChip | copiedToClipboard | heldForSecureField | queuedForRetry | silent

inductive State where
  | idle | warming | recording (locked : Bool) | finalizing | transcribing | inserting
  | cancelled | failed (reason : Failure) | done (result : Outcome)

inductive Event where
  | hotkeyBegin | lockIn | finalize | cancel | abortAccidental
  | engineStarted | engineFailed (reason : Failure) | audioFinalized | noAudioCaptured | silenceOnly
  | transcriptReady | transcriptFailed (reason : Failure) | queuedForRetry
  | inserted | insertionFellBackToClipboard | frontmostChangedAwaitingChip | insertionBlockedSecure
  deriving DecidableEq

def step : State → Event → Option State
  | .idle, .hotkeyBegin | .done _, .hotkeyBegin | .cancelled, .hotkeyBegin
  | .failed _, .hotkeyBegin => some .warming
  | .warming, .engineStarted => some (.recording false)
  | .recording false, .lockIn => some (.recording true)
  | .warming, .abortAccidental | .recording _, .abortAccidental
  | .warming, .cancel | .recording _, .cancel
  | .finalizing, .cancel | .transcribing, .cancel => some .cancelled
  | .warming, .finalize | .recording _, .finalize
  | .recording _, .engineFailed _ => some .finalizing
  | .warming, .engineFailed reason | .finalizing, .engineFailed reason
  | .transcribing, .transcriptFailed reason => some (.failed reason)
  | .finalizing, .noAudioCaptured => some (.failed .noAudio)
  | .finalizing, .audioFinalized => some .transcribing
  | .finalizing, .silenceOnly | .transcribing, .silenceOnly => some (.done .silent)
  | .transcribing, .queuedForRetry => some (.done .queuedForRetry)
  | .transcribing, .transcriptReady => some .inserting
  | .inserting, .inserted => some (.done .inserted)
  | .inserting, .insertionFellBackToClipboard => some (.done .copiedToClipboard)
  | .inserting, .frontmostChangedAwaitingChip => some (.done .awaitingChip)
  | .inserting, .insertionBlockedSecure => some (.done .heldForSecureField)
  | _, _ => none

def terminal : State → Bool
  | .done _ | .failed _ | .cancelled => true
  | _ => false

def canCancel : State → Bool
  | .warming | .recording _ | .finalizing | .transcribing => true
  | _ => false

-- Ignored inputs leave the state intact and are allowed anywhere.
def run (s : State) : List Event → State
  | [] => s
  | e :: es => run ((step s e).getD s) es

/-- Only a fresh start can leave a terminal state. -/
theorem terminalStep (s : State) (e : Event) (ended : terminal s = true) :
    step s e = if e = .hotkeyBegin then some .warming else none := by
  cases s <;> simp [terminal] at ended <;> cases e <;> rfl

/-- Later inputs preserve the exact terminal result until the next start. -/
theorem terminalStable (s : State) (events : List Event) (ended : terminal s = true)
    (same : .hotkeyBegin ∉ events) : run s events = s := by
  induction events with
  | nil => rfl
  | cons e es ih =>
    simp only [List.mem_cons, not_or] at same
    obtain ⟨different, rest⟩ := same
    simp only [run, terminalStep s e ended, Ne.symm different, ↓reduceIte]
    exact ih rest

/-- Cancellation is accepted up to and including transcription. -/
theorem cancelBoundary (s : State) :
    step s .cancel = if canCancel s then some .cancelled else none := by
  cases s <;> simp [step, canCancel]

/-- An accepted cancellation survives any number of late replies and insertion events. -/
theorem cancelStaysCancelled (s : State) (events : List Event) (allowed : canCancel s = true)
    (same : .hotkeyBegin ∉ events) : run s (.cancel :: events) = .cancelled := by
  rw [run, cancelBoundary, allowed]
  exact terminalStable .cancelled events rfl same

/-- Engine failure during recording takes the same path as release, even when locked. -/
theorem recordingFailure (locked : Bool) (reason : Failure) :
    step (.recording locked) (.engineFailed reason) = some .finalizing ∧
    step (.recording locked) .finalize = some .finalizing := by
  cases locked <;> exact ⟨rfl, rfl⟩

/-- Audio must finish finalizing before transcription can start. -/
theorem transcriptionGate (s : State) (e : Event) :
    step s e = some .transcribing ↔ s = .finalizing ∧ e = .audioFinalized := by
  unfold step
  split <;> simp_all <;> grind

/-- Only a ready transcript from the transcribing state authorizes insertion. -/
theorem insertionGate (s : State) (e : Event) :
    step s e = some .inserting ↔ s = .transcribing ∧ e = .transcriptReady := by
  unfold step
  split <;> simp_all <;> grind

def rank : State → Nat
  | .idle => 0
  | .warming => 1
  | .recording locked => if locked then 3 else 2
  | .finalizing => 4
  | .transcribing => 5
  | .inserting => 6
  | _ => 7

/-- Every accepted step within a session advances strictly. -/
theorem advances (moved : step s e = some next) (same : e ≠ .hotkeyBegin) :
    rank s < rank next := by
  unfold step at moved
  split at moved <;> cases moved <;> simp_all [rank] <;> split <;> decide

-- Count actual entries into a phase. Ignored starts and repeated replies
-- must not create another opportunity to insert.
def entries (weight : State → Nat) (s : State) : List Event → Nat
  | [] => 0
  | e :: es =>
    match step s e with
    | none => entries weight s es
    | some next => weight next + entries weight next es

def start : State → Nat
  | .warming => 1
  | _ => 0

def insertion : State → Nat
  | .inserting => 1
  | _ => 0

def pending : State → Nat
  | .warming | .recording _ | .finalizing | .transcribing => 1
  | _ => 0

/-- Only starting a session gives the reducer another chance to insert. -/
theorem insertionStep (moved : step s e = some next) :
    insertion next + pending next ≤ pending s + start next := by
  unfold step at moved
  split at moved <;> cases moved <;> simp [insertion, pending, start]

/-- Count accepted starts and insertion attempts across arbitrarily many sessions. -/
theorem insertionBound (s : State) (events : List Event) :
    entries insertion s events ≤ entries start s events + pending s := by
  induction events generalizing s with
  | nil => simp [entries]
  | cons e es ih =>
    rw [entries, entries]
    cases moved : step s e with
    | none => exact ih s
    | some next =>
      have single := insertionStep moved
      have later := ih next
      simp only
      omega

/-- A new session is required for every entry into insertion, even after cancellation. -/
theorem oneInsertionPerStart (events : List Event) :
    entries insertion .idle events ≤ entries start .idle events := by
  exact insertionBound .idle events

/-- From warming there are at most six more accepted steps, however many inputs are ignored. -/
theorem sessionBound (s : State) (events : List Event) (same : .hotkeyBegin ∉ events) :
    entries (fun _ => 1) s events + rank s ≤ 7 := by
  induction events generalizing s with
  | nil => cases s <;> simp [entries, rank] <;> split <;> decide
  | cons e es ih =>
    simp only [List.mem_cons, not_or] at same
    obtain ⟨different, rest⟩ := same
    rw [entries]
    split
    · exact ih s rest
    · rename_i next moved
      have increases := advances moved (Ne.symm different)
      have remaining := ih next rest
      omega

end Session
