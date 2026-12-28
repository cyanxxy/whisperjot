import Batch

namespace Insertion
open Session

inductive AX where
  | landed | secureField | focusElsewhere | focusUnknown | notPossible
  deriving DecidableEq

inductive Paste where
  | posted | read | unread | notPosted | interrupted
  deriving DecidableEq

structure Attempt where
  initialSecure : Bool
  ax : AX
  laterSecure : Bool
  canPost : Bool
  paste : Paste
  copySucceeded : Bool

-- Distinguish a best-effort insert from one eligible for Return.
inductive Route where
  | blocked | direct | confirmedPaste | bestEffort | copied | interrupted
  deriving DecidableEq

def route (a : Attempt) : Route :=
  if a.initialSecure then .blocked
  else match a.ax with
  | .landed => .direct
  | .secureField => .blocked
  | _ =>
    if a.laterSecure then .blocked
    else if !a.canPost then if a.copySucceeded then .copied else .interrupted
    else match a.paste with
    | .read => .confirmedPaste
    | .posted => .bestEffort
    | .unread => .copied
    | .notPosted => if a.copySucceeded then .copied else .interrupted
    | .interrupted => .interrupted

def receipt : Route → Event
  | .blocked => .insertionBlockedSecure
  | .direct | .confirmedPaste | .bestEffort => .inserted
  | .copied => .insertionFellBackToClipboard
  | .interrupted => .frontmostChangedAwaitingChip

def useBoard (a : Attempt) : Bool :=
  !a.initialSecure && a.ax != .secureField && a.ax != .landed && !a.laterSecure

structure Focus where
  began : Option Nat
  target : Option Nat
  current : Option Nat
  changedField : Bool
  secureNow : Bool
  setting : Bool

def sendReturn (a : Attempt) (f : Focus) (allow : Bool) : Bool :=
  let same := allow && f.began.isSome && f.target == f.began
  let confirmed := match route a with
    | .direct => true
    | .confirmedPaste => a.ax != .focusElsewhere
    | _ => false
  same && confirmed && f.setting && !f.changedField && f.current == f.target && !f.secureNow

theorem protectedField (a : Attempt) :
    route a = .blocked ↔ a.initialSecure ∨ a.ax = .secureField ∨ (a.ax ≠ .landed ∧ a.laterSecure) := by
  unfold route; grind

theorem noClipboard (a : Attempt) :
    useBoard a = false ↔ route a = .blocked ∨ route a = .direct := by
  rw [protectedField]
  unfold route useBoard; grind

theorem pasteGuard (a : Attempt) :
    route a = .confirmedPaste ↔ useBoard a ∧ a.canPost ∧ a.paste = .read := by
  unfold route useBoard; grind

theorem copiedExactly (a : Attempt) :
    route a = .copied ↔ useBoard a ∧
      ((a.canPost ∧ a.paste = .unread) ∨ (a.copySucceeded ∧ (a.canPost = false ∨ a.paste = .notPosted))) := by
  unfold route useBoard; grind

theorem refusedCopy (a : Attempt) (board : useBoard a) (refused : a.copySucceeded = false)
    (fallback : a.canPost = false ∨ a.paste = .notPosted) :
    (step .inserting (receipt (route a))).map Feedback.present = some .interrupted := by
  have interrupted : route a = .interrupted := by unfold useBoard at board; unfold route; grind
  rw [interrupted]; rfl

theorem secureReceipt (a : Attempt) (protectedInput : a.initialSecure ∨ a.ax = .secureField) :
    step .inserting (receipt (route a)) = some (.done .heldForSecureField) ∧ useBoard a = false := by
  have blocked := (protectedField a).mpr (by grind)
  rw [blocked]
  exact ⟨rfl, (noClipboard a).mpr (.inl blocked)⟩

theorem returnExactly (a : Attempt) (f : Focus) (allow : Bool) :
    sendReturn a f allow ↔ allow ∧ f.setting ∧ f.changedField = false ∧ f.secureNow = false ∧
      (∃ pid, f.began = some pid ∧ f.target = some pid ∧ f.current = some pid) ∧
      (route a = .direct ∨ (route a = .confirmedPaste ∧ a.ax ≠ .focusElsewhere)) := by
  unfold sendReturn
  cases route a <;> cases f.began <;> simp <;> grind

theorem returnImpliesInsertion (a : Attempt) (f : Focus) (allow : Bool) (sent : sendReturn a f allow) :
    (step .inserting (receipt (route a))).map Feedback.present = some .inserted := by
  obtain ⟨_, _, _, _, _, h⟩ := (returnExactly _ _ _).mp sent
  rcases h with direct | ⟨pasted, _⟩
  · rw [direct]; rfl
  · rw [pasted]; rfl

theorem launcherCannotSubmit (a : Attempt) (f : Focus) (allow : Bool) (panel : a.ax = .focusElsewhere) :
    sendReturn a f allow = false := by
  have direct : route a ≠ .direct := by unfold route; grind
  rw [Bool.eq_false_iff]; intro h; rw [returnExactly] at h; grind

theorem unconfirmedCannotSubmit (a : Attempt) (f : Focus) (allow : Bool)
    (pasted : useBoard a) (unconfirmed : a.paste ≠ .read) :
    sendReturn a f allow = false := by
  have notDirect := noClipboard a
  rw [Bool.eq_false_iff]; intro h; rw [returnExactly, pasteGuard] at h; grind

/-- Compose the real release policy with both the reply and the insertion
    ladder. Even an AX success cannot bypass ownership or missing words. -/
theorem submittedTranscript (owner : Delivery.Owner) (tag : Nat) (r : Delivery.Reply)
    (gap : Bool) (a : Attempt) (f : Focus) (sent : sendReturn a f (Delivery.submit owner tag r gap)) :
    owner.generation = tag ∧ owner.state = .transcribing ∧ gap = false ∧
      (∃ src, r = .words src false) ∧ f.secureNow = false ∧ f.changedField = false := by
  rw [returnExactly, Delivery.submitExactly] at sent
  grind

theorem batchProvenance (n : Nat) (q : Bool) (v : Batch.Detector) (d : Bool)
    (first second : Batch.Answer) (owner tag : Nat) (gap : Bool) (a : Attempt) (f : Focus)
    (sent : sendReturn a f (Delivery.submit ⟨owner, .transcribing⟩ tag
      (Batch.run n q v d first second).result gap)) :
    6400 ≤ n ∧ v ≠ .no ∧ (first = .valid false ∨
      (n ≥ 8000 ∧ d = false ∧ (first = .foreign ∨ first = .empty) ∧ second = .valid false)) := by
  rw [returnExactly, Batch.submitFromBatch, Batch.resendExactly] at sent
  grind

end Insertion
