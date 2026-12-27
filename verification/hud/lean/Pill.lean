/-
Recording controls for the macOS pill. See ../README.md for the event
boundary. Lean 4.37.1, Theorem Proving in Lean 4, "Induction and Recursion"
and "Axioms and Computation", checked 2026-12-27.
-/
namespace Pill

inductive Overlay where
  | clear | headset | coaching

inductive Stage where
  | finalizing | transcribing | inserting

inductive Preview where
  | empty | live | correction

inductive State where
  | rest
  | warming (headset : Bool)
  | recording (locked : Bool) (overlay : Overlay)
  | processing (stage : Stage) (slow : Bool) (preview : Preview)
  | success | error

inductive Event where
  | start | headset | ready | audio | lock | coach | dismiss
  | release | stop | cancel | timeout | live | correct | clear
  | fail | transcribe | insert | finish

-- None means outside this trace language, not an assertion about how
-- the OS or the coordinator handles an unexpected input.
def step : State → Event → Option State
  | .rest, .start | .success, .start | .error, .start => some (.warming false)
  | .rest, .headset | .success, .headset | .error, .headset => some (.warming true)
  | .success, .dismiss | .error, .dismiss => some .rest
  | .warming headset, .ready => some (.recording false (if headset then .headset else .clear))
  | .recording locked .headset, .audio => some (.recording locked .clear)
  | .recording false overlay, .lock =>
      some (.recording true (match overlay with | .headset => .headset | _ => .clear))
  | .recording locked .clear, .coach | .recording locked .coaching, .coach =>
      some (.recording locked .coaching)
  | .recording locked .coaching, .dismiss => some (.recording locked .clear)
  | .warming _, .release | .recording .., .release | .recording true _, .stop =>
      some (.processing .finalizing false .empty)
  | .warming _, .cancel | .recording .., .cancel
  | .processing .finalizing .., .cancel | .processing .transcribing .., .cancel => some .rest
  | .processing stage false words, .timeout => some (.processing stage true words)
  | .processing stage slow _, .live => some (.processing stage slow .live)
  | .processing stage slow _, .correct => some (.processing stage slow .correction)
  | .processing stage slow _, .clear => some (.processing stage slow .empty)
  | .processing .finalizing .., .fail | .processing .transcribing .., .fail => some .error
  | .processing .finalizing slow words, .transcribe => some (.processing .transcribing slow words)
  | .processing .transcribing slow words, .insert => some (.processing .inserting slow words)
  | .processing .inserting .., .finish => some .success
  | _, _ => none

inductive Display where
  | rest | held | locked | notice | lockedNotice | processing | slow | success | error

def display : State → Display
  | .rest => .rest
  | .warming true => .notice
  | .warming false => .held
  | .recording locked .clear => if locked then .locked else .held
  | .recording locked _ => if locked then .lockedNotice else .notice
  | .processing _ slow _ => if slow then .slow else .processing
  | .success => .success
  | .error => .error

def hasStop : Display → Bool
  | .locked | .lockedNotice => true
  | _ => false

def isSlow : Display → Bool
  | .slow => true
  | _ => false

-- Histories are newest first. The specification reads only the events,
-- independently of the overlay, preview and state stored by the reducer.
inductive Trace : List Event → State → Prop where
  | initial : Trace [] .rest
  | next : Trace past before → step before event = some after → Trace (event :: past) after

def lockedSince : List Event → Bool
  | [] => false
  | .lock :: _ => true
  | .stop :: _ | .release :: _ | .cancel :: _ => false
  | _ :: past => lockedSince past

def slowSince : List Event → Bool
  | [] => false
  | .timeout :: _ => true
  | .finish :: _ | .fail :: _ | .cancel :: _ => false
  | _ :: past => slowSince past

theorem controlsFollowHistory (h : Trace events state) :
    hasStop (display state) = lockedSince events ∧
    isSlow (display state) = slowSince events := by
  induction h with
  | initial => exact ⟨rfl, rfl⟩
  | @next past before event after _ moved ih =>
    unfold step at moved
    split at moved <;> cases moved <;>
      simp_all [lockedSince, slowSince, display, hasStop, isSlow] <;> grind

-- A visible Stop must be actionable, including on a locked notice. No
-- second click may be accepted while the first one is finalizing.
theorem stopAction (s : State) :
    step s .stop = if hasStop (display s) then some (.processing .finalizing false .empty) else none := by
  cases s with
  | recording locked overlay => cases locked <;> cases overlay <;> rfl
  | warming headset => cases headset <;> rfl
  | processing stage slow words => cases stage <;> cases slow <;> rfl
  | _ => rfl

theorem handsFreeStop (h : Trace events state) (locked : lockedSince events = true) :
    hasStop (display state) = true ∧
    step state .stop = some (.processing .finalizing false .empty) ∧
    step (.processing .finalizing false .empty) .stop = none := by
  have visible := (controlsFollowHistory h).1.trans locked
  exact ⟨visible, by rw [stopAction, visible]; rfl, rfl⟩

theorem slowFeedback (stage : Stage) (words : Preview) :
    step (.processing stage false words) .timeout = some (.processing stage true words) ∧
    display (.processing stage true words) = .slow ∧
    step (.processing stage true words) .timeout = none := by
  cases stage <;> exact ⟨rfl, rfl, rfl⟩

end Pill
