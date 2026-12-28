import Gesture
import Interruption
import Clipboard
import Turn
import Hints

namespace Lifecycle

/-- The coordinator interprets a fresh tap during a UI-started lock as
    Stop, even if the tap would normally abort an accidental recording. -/
def interrupt (s : Session.State) (pendingLock : Bool) : Option Session.Event :=
  match s with
  | .recording true => some .finalize
  | .warming => if pendingLock then some .finalize else some .cancel
  | .recording false => some .cancel
  | _ => none

theorem protectLock (s : Session.State) (pendingLock : Bool)
    (locked : s = .recording true ∨ (s = .warming ∧ pendingLock)) :
    (interrupt s pendingLock).bind (Session.step s) = some .finalizing := by
  rcases locked with h | ⟨h, p⟩ <;> simp_all [interrupt, Session.step]

theorem inFlightIgnoresTap (s : Session.State) (pendingLock : Bool)
    (busy : s = .finalizing ∨ s = .transcribing ∨ s = .inserting) :
    interrupt s pendingLock = none := by rcases busy with h | h | h <;> simp [h, interrupt]

/-- Every delivered clear is authoritative, so the existing validation
    failure preserves the recording without initiating batch or insertion. -/
theorem clearReceipt (s : Turn.State) (smart timely dropped : Bool) (frames accepted : Nat)
    (cleared : Turn.finish smart s timely dropped frames accepted = some [])
    (batch : Delivery.Reply) :
    smart ∧ s.finals.getLast? = some [] ∧ accepted = frames * 2 ∧
    Delivery.useBatch .cleared = false ∧
    Session.step .transcribing (Delivery.event (Delivery.resolve .cleared batch)) =
      some (.failed .validation) := by
  rw [Turn.promotionGate, Turn.clearExactly] at cleared
  have safe := Delivery.clearedSafe batch
  grind

/-- With the general, unordered input contract, no client observing only
    the current snapshot can both accept a completed one-piece answer and
    reject that same prefix if a final is still in flight. -/
theorem indistinguishableEnd (accept : Turn.State → Bool) :
    let s := [Turn.Event.final [1], .beginEnd, .flushed, .complete].foldl Turn.step {}
    let later := Turn.step s (.final [2])
    ¬ ((accept s ↔ Turn.finish false s true false 4 8 = some [1]) ∧
       (accept s ↔ Turn.finish false later true false 4 8 = some [1])) := by
  intro s later
  have first : Turn.finish false s true false 4 8 = some [1] := rfl
  have last : Turn.finish false later true false 4 8 = some [1,2] := rfl
  simp [first, last]

-- Each segment has a primary, at most one transient retry, and at most
-- one second chance. Budget and response schedules can differ per stage.
structure Stage where
  selection : Hints.Selection
  again : Bool
  responses : List Hints.Answer
  budget : Nat
  script : Hints.Request → List Continuation.Round

def uploads (s : Stage) : Nat :=
  Hints.uploads s.budget s.script (Hints.attempt s.selection.own
    (Hints.choices s.selection s.again) s.responses).calls

theorem segmentBound (primary transient second : Stage) :
    uploads primary + uploads transient + uploads second ≤ 180 := by
  have bound : ∀ s, uploads s ≤ 60 := fun s => Hints.composedBound _ _ _ _ _
  have := bound primary
  have := bound transient
  have := bound second
  omega

end Lifecycle
