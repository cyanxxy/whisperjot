import Revision
import Drain
import Stream
import Insertion
import Notices
import Correction

namespace RetryUI

-- RetryQueue.RetryOutcome and the information the corresponding notice
-- communicates. A block has a separate account notice. Deletion is quiet.
inductive Outcome where
  | recovered | recoveredPartly | queuedForNetwork | waitingForOriginalService
  | manualRetryRequired | detailsUnavailable
  | offline | blocked | failed | failedKeptText | saveFailed | keptCorrection
  | audioGone (hasText : Bool) | deleted | busy | localBusy | inFlight
  deriving DecidableEq

inductive Message where
  | saved | incomplete | automatic | switchBack | offline | failed | original
  | manualOnly | unavailable
  | unsaved | correction | onlyText | noRecording | busy | localBusy | inFlight
  deriving DecidableEq

def notice : Outcome → Option Message × Bool
  | .recovered => (some .saved, true)
  | .recoveredPartly => (some .incomplete, false)
  | .queuedForNetwork => (some .automatic, false)
  | .waitingForOriginalService => (some .switchBack, false)
  | .manualRetryRequired => (some .manualOnly, false)
  | .detailsUnavailable => (some .unavailable, false)
  | .offline => (some .offline, false)
  | .blocked | .deleted => (none, false)
  | .failed => (some .failed, false)
  | .failedKeptText => (some .original, false)
  | .saveFailed => (some .unsaved, false)
  | .keptCorrection => (some .correction, false)
  | .audioGone true => (some .onlyText, false)
  | .audioGone false => (some .noRecording, false)
  | .busy => (some .busy, false)
  | .localBusy => (some .localBusy, false)
  | .inFlight => (some .inFlight, false)

def reported (r : Revision.Receipt) : Option Message × Bool :=
  match r with
  | .full => notice .recovered
  | .partialText => notice .recoveredPartly
  | .kept => notice .failedKeptText
  | .correction => notice .keptCorrection
  | .saveFailed => notice .saveFailed
  | .failed => notice .failed
  | _ => (none, false) -- no returned transcript to adjudicate

theorem successCue (o : Outcome) : (notice o).2 ↔ o = .recovered := by
  cases o <;> simp [notice] <;> split <;> simp_all

theorem quietOutcomes (o : Outcome) :
    (notice o).1 = none ↔ o = .blocked ∨ o = .deleted := by
  cases o <;> simp [notice] <;> split <;> simp_all

theorem savedOnly (s : Revision.State) (old : Revision.Words) (a : Revision.Result) (write : Bool) :
    (reported (Revision.verdict s old (some a) write)).2 ↔
      s.existsOnDisk ∧ s.words.revision = old.revision ∧ s.words.clean = old.clean ∧
        write ∧ a.incomplete = false := by
  simp [Revision.verdict, Revision.stronger]
  split <;> simp_all [reported, notice] <;> grind

theorem partialWarning (s : Revision.State) (old : Revision.Words) (a : Revision.Result)
    (short : a.incomplete) (write : Bool) :
    (reported (Revision.verdict s old (some a) write)).1 = some .incomplete ↔
      s.existsOnDisk ∧ s.words.revision = old.revision ∧ s.words.clean = old.clean ∧
      Revision.stronger old a ∧ write := by
  simp [Revision.verdict, short]
  split <;> simp_all [reported, notice] <;> grind

theorem fixBeforeSuccess (s : Revision.State) (old : Revision.Words) (a : Revision.Result)
    (existsRow : s.existsOnDisk) (edit : s.words.revision ≠ old.revision) (w : Bool) :
    reported (Revision.verdict s old (some a) w) = (some .correction, false) := by
  simp [Revision.verdict, existsRow, edit, reported, notice]

-- Manual Retry may use a different service once. If it goes offline
-- the automatically queued recording retains its original destination.
def parked (manual words write : Bool) (saved : Option Nat) (chosen : Nat) : Outcome :=
  if manual then .manualRetryRequired
  else if words then .offline
  else if !(Recovery.matchesProvider saved chosen) then .waitingForOriginalService
  else if write then .queuedForNetwork else .saveFailed

theorem promiseExactly (manual words write : Bool) (saved : Option Nat) (chosen : Nat) :
    (notice (parked manual words write saved chosen)).1 = some .automatic ↔
      manual = false ∧ words = false ∧ write ∧ Recovery.matchesProvider saved chosen := by
  unfold parked; split <;> simp_all [notice] <;> split <;> simp_all <;> grind

theorem switchBack (original chosen : Nat) (different : original ≠ chosen) :
    notice (parked false false true (some original) chosen) = (some .switchBack, false) := by
  simp [parked, Recovery.matchesProvider, different, notice]

-- Each automatic drain consults the durable permission before dispatch.
-- A refused one-time request leaves a manual row in exactly that state.
def attempt (saved : Option Nat) (allow : Bool) : List Nat → List Nat
  | [] => []
  | p :: ps =>
    if allow && Recovery.matchesProvider saved p then [p] else attempt saved allow ps

theorem failedOneTime (original : Option Nat) (service : Nat) (words write : Bool) (triggers : List Nat) :
    let response := parked true words write original service
    attempt original (response == .queuedForNetwork) triggers = [] := by
  induction triggers <;> simp_all [attempt, parked]

end RetryUI
