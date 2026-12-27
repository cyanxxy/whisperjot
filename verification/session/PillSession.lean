import Pill
import Session

namespace Session

-- Dismissing a terminal frame does not reset the underlying session.
def agrees : Pill.State → State → Prop
  | .rest, s => s = .idle ∨ terminal s = true
  | .warming _, s => s = .warming
  | .recording locked _, s => s = .recording locked
  | .processing stage .., s => s = match stage with
    | .finalizing => .finalizing
    | .transcribing => .transcribing
    | .inserting => .inserting
  | .success, s => s = .done .inserted
  | .error, s => s = .failed .noAudio ∨ s = .failed .network

-- The same event mapping as HUD.swift. Only display events can stutter.
-- An ignored core command fails the projection rather than silently passing.
def drive (s : State) : Pill.Event → Option State
  | .start | .headset => step s .hotkeyBegin
  | .ready => step s .engineStarted
  | .lock => step s .lockIn
  | .release | .stop => step s .finalize
  | .cancel => step s .cancel
  | .transcribe => step s .audioFinalized
  | .insert => step s .transcriptReady
  | .finish => step s .inserted
  | .fail => match s with
    | .finalizing => step s .noAudioCaptured
    | _ => step s (.transcriptFailed .network)
  | .audio | .coach | .dismiss | .timeout | .live | .correct | .clear => some s

-- Pill.Trace stores the most recent event first.
def replay : List Pill.Event → Option State
  | [] => some .idle
  | e :: past => (replay past).bind fun s => drive s e

/-- Each accepted pill event preserves agreement with the session. -/
theorem matchingStep (matchBefore : agrees before core) (moved : Pill.step before e = some after) :
    ∃ next, drive core e = some next ∧ agrees after next := by
  unfold Pill.step at moved
  split at moved <;> cases moved <;> simp only [agrees] at matchBefore <;> subst_vars
  all_goals simp [drive, step, agrees, terminal]
  all_goals try cases core <;> simp_all [terminal]

/-- Every legal pill history has a matching session history from idle. -/
theorem matchingHistory (h : Pill.Trace events frame) :
    ∃ s, replay events = some s ∧ agrees frame s := by
  induction h with
  | initial => exact ⟨.idle, rfl, Or.inl rfl⟩
  | next _ moved ih =>
    obtain ⟨core, ran, related⟩ := ih
    rw [replay, ran]
    exact matchingStep related moved

/-- A locked pill and the underlying session agree before and after a Stop click. -/
theorem stopFinalizesRecording (h : Pill.Trace events frame) (locked : Pill.lockedSince events = true) :
    Pill.hasStop (Pill.display frame) = true ∧
    replay events = some (.recording true) ∧
    replay (.stop :: events) = some .finalizing := by
  obtain ⟨visible, action, _⟩ := Pill.handsFreeStop h locked
  obtain ⟨core, ran, related⟩ := matchingHistory h
  have recording : core = .recording true := by
    unfold Pill.step at action
    split at action <;> cases action <;> simp_all [agrees]
  subst core
  rw [replay, ran]
  exact ⟨visible, rfl, rfl⟩

end Session
