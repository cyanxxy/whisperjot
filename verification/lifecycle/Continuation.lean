/-
EngineHTTP.post and GeminiClient.continuedInteraction. Time is measured
in monotonic milliseconds. Tokens are opaque IDs. Each word-bearing
fragment represents an ordered list, independent of punctuation joining.
Lean 4.37.1, Induction and Recursion, checked 2026-12-28.
-/
namespace Continuation

def waitAllowed (budget elapsed hint : Nat) : Bool :=
  hint ≤ 8000 && elapsed + hint < budget

-- An admitted sleep can end arbitrarily late. Recheck before preparing
-- another upload, after adding the actual delay to the first attempt.
def resend (budget elapsed hint late : Nat) (cancelled : Bool) : Option Nat :=
  if waitAllowed budget elapsed hint && !cancelled then
    let left := budget - (elapsed + hint + late)
    if left > 0 then some left else none
  else none

theorem resendExactly (b e h l left : Nat) (cancel : Bool) :
    resend b e h l cancel = some left ↔
      cancel = false ∧ h ≤ 8000 ∧ left > 0 ∧ e + h + l + left = b := by
  simp [resend, waitAllowed]; grind

theorem expiredWake (b e h l : Nat) (cancel : Bool) (expired : b ≤ e + h + l) :
    resend b e h l cancel = none := by
  simp [resend, Nat.sub_eq_zero_of_le expired]

theorem cancellationDuringWait (b e h l : Nat) : resend b e h l true = none := by
  simp [resend]

inductive Reply where
  | more (fragment : List Nat) (token : Nat)
  | done (fragment : List Nat) (cutShort : Bool)
  | failed | cancelled -- includes cancellation on a buffered reply

structure Round where
  elapsed : Nat
  reply : Reply

inductive Outcome where
  | complete (text : List Nat) | kept (text : List Nat) | error | cancelled

def salvage (acc : List Nat) : Outcome := if acc.isEmpty then .error else .kept acc

abbrev Request := Option Nat × Nat
abbrev Run := List Request × Outcome

def run (fuel budget : Nat) (token : Option Nat) (acc : List Nat) (script : List Round) : Run :=
  match fuel, script with
  | 0, _ | _, [] => ([], salvage acc)
  | n + 1, r :: rs =>
    if budget ≤ 2000 then ([], salvage acc) else
    let sent := (token, budget)
    match r.reply with
    | .cancelled => ([sent], .cancelled)
    | .failed => ([sent], salvage acc)
    | .done text cut => ([sent], if cut then .kept (acc ++ text) else .complete (acc ++ text))
    | .more text next =>
      let later := run n (budget - r.elapsed) (some next) (acc ++ text) rs
      (sent :: later.1, later.2)

theorem bounded (fuel b : Nat) (token : Option Nat) (acc : List Nat) (rs : List Round) :
    (run fuel b token acc rs).1.length ≤ fuel := by
  induction fuel generalizing b token acc rs with
  | zero => simp [run]
  | succ n ih =>
    cases rs with
    | nil => simp [run]
    | cons r rs =>
      cases h : r.reply <;> simp [run, h] <;> split <;> simp [ih]

theorem requestBudget (fuel b : Nat) (token : Option Nat) (acc : List Nat) (rs : List Round)
    (request : Request) (used : request ∈ (run fuel b token acc rs).1) :
    2000 < request.2 ∧ request.2 ≤ b := by
  induction fuel generalizing b token acc rs with
  | zero => simp [run] at used
  | succ n ih =>
    cases rs with
    | nil => simp [run] at used
    | cons r rs =>
      rw [run] at used
      split at used
      · simp at used
      · cases h : r.reply <;> simp [h] at used <;> grind

/-- The second request, if any, has exactly the latest token and
    residual budget, even for a repeated token. -/
theorem resumedRequest (n b elapsed next : Nat) (t : Option Nat) (words text : List Nat)
    (rs : List Round) (q : Request) (tail : List Request)
    (second : (run (n+1) b t words (⟨elapsed, .more text next⟩ :: rs)).1 =
        (t, b) :: q :: tail) :
    q = (some next, b - elapsed) ∧ 2000 < b - elapsed := by
  cases n <;> cases rs <;> simp [run] at second
  all_goals grind

theorem cancelledReply (n b elapsed : Nat) (t : Option Nat) (acc : List Nat) (rs : List Round)
    (sent : b > 2000) :
    run (n+1) b t acc (⟨elapsed, .cancelled⟩ :: rs) = ([(t, b)], .cancelled) := by
  simp [run, Nat.not_le.mpr sent]

theorem failedRound (n b elapsed : Nat) (t : Option Nat) (acc : List Nat) (rs : List Round) :
    (run (n+1) b t acc (⟨elapsed, .failed⟩ :: rs)).2 = salvage acc := by
  simp [run]; split <;> rfl

theorem deadlineSalvage (n b : Nat) (t : Option Nat) (acc : List Nat) (rs : List Round)
    (late : b ≤ 2000) : run n b t acc rs = ([], salvage acc) := by
  cases n <;> cases rs <;> simp [run, late]

def preserves (acc : List Nat) : Outcome → Prop
  | .error => acc = []
  | .cancelled => True
  | .complete text | .kept text => acc <+: text

/-- No later failure, clock expiry or round cap may delete received
    words. User cancellation is the sole explicit exception. -/
theorem prefixSurvives (fuel b : Nat) (token : Option Nat) (acc : List Nat) (rs : List Round) :
    preserves acc (run fuel b token acc rs).2 := by
  have kept : preserves acc (salvage acc) := by cases acc <;> simp [salvage, preserves]
  induction fuel generalizing b token acc rs with
  | zero => exact kept
  | succ n ih =>
    cases rs with
    | nil => exact kept
    | cons r rs =>
      rw [run]
      split
      · exact kept
      · cases h : r.reply with
        | failed => exact kept
        | cancelled => trivial
        | done text cut => cases cut <;> simp [preserves]
        | more text next =>
          have recovers : preserves (acc ++ text) (salvage (acc ++ text)) := by
            cases acc ++ text <;> simp [salvage, preserves]
          have later := ih (b - r.elapsed) (some next) (acc ++ text) rs recovers
          simp only
          cases h' : (run n (b - r.elapsed) (some next) (acc ++ text) rs).2 <;>
            simp [h', preserves] at *
          all_goals first | exact List.IsPrefix.trans ⟨text, rfl⟩ later | exact later.1

end Continuation
