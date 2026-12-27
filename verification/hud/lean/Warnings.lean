/-
Projection of the pill scheduler onto pending warnings and newly selected
warning frames. A visible warning remaining on screen is not a new display.
-/
namespace Pill

inductive Signal (α : Type) where
  | offer (reason : α)
  | opportunity
  | other

variable {α : Type} [DecidableEq α]

def warningStep : List α → Signal α → List α × List α
  | queue, .offer w => (if w ∈ queue then queue else queue ++ [w], [])
  | w :: rest, .opportunity => (rest, [w])
  | queue, _ => (queue, [])

theorem distinctWarnings (queue : List α) (signal : Signal α) (unique : queue.Nodup) :
    (warningStep queue signal).1.Nodup := by
  cases signal with
  | other => exact unique
  | opportunity =>
    cases queue with
    | nil => exact unique
    | cons w rest => exact (List.nodup_cons.mp unique).2
  | offer w =>
    by_cases waiting : w ∈ queue
    · simpa [warningStep, waiting] using unique
    · simp [warningStep, waiting, List.nodup_append, unique]
      grind

def shown (queue : List α) : List (Signal α) → List α
  | [] => []
  | signal :: later =>
    let (pending, selected) := warningStep queue signal
    selected ++ shown pending later

def opportunities : List (Signal α) → Nat
  | [] => 0
  | .opportunity :: later => opportunities later + 1
  | _ :: later => opportunities later

-- Later arrivals may lengthen the suffix, never the prefix being served.
theorem warningOrder (front back : List α) (events : List (Signal α)) :
    (shown (front ++ back) events).take front.length = front.take (opportunities events) := by
  induction events generalizing front back with
  | nil => simp [shown, opportunities]
  | cons signal later ih =>
    cases signal with
    | other => exact ih front back
    | offer w =>
      by_cases admitted : w ∈ front ++ back
      · simpa [shown, warningStep, opportunities, admitted] using ih front back
      · simpa [shown, warningStep, opportunities, admitted, List.append_assoc] using ih front (back ++ [w])
    | opportunity =>
      cases front with
      | nil => simp
      | cons w rest => simp [shown, warningStep, opportunities, ih rest back]

theorem warningProgress (queue : List α) (events : List (Signal α))
    (enough : queue.length ≤ opportunities events) :
    (shown queue events).take queue.length = queue := by
  simpa [List.take_of_length_le enough] using warningOrder queue [] events

inductive Reason where
  | partialTranscript | microphoneGap
  deriving DecidableEq

theorem atMostTwo (q : List Reason) (h : q.Nodup) : q.length ≤ 2 := by
  match q with
  | [] | [_] | [_, _] => simp
  | a :: b :: c :: _ =>
    simp only [List.nodup_cons, List.mem_cons] at h
    cases a <;> cases b <;> cases c <;> simp_all

-- End the history at the second eligible dismissal or cancellation.
-- A duplicate offer can be satisfied by its already pending frame.
theorem warningWithinTwo (queue : List Reason) (unique : queue.Nodup)
    (reason : Reason) (later : List (Signal Reason)) (two : opportunities later = 2) :
    reason ∈ shown queue (.offer reason :: later) := by
  let pending := (warningStep queue (.offer reason)).1
  have waiting : reason ∈ pending := by
    by_cases h : reason ∈ queue <;> simp [pending, warningStep, h]
  have bound : pending.length ≤ opportunities later := by
    rw [two]
    exact atMostTwo pending (distinctWarnings queue (.offer reason) unique)
  have progress := warningProgress pending later bound
  rw [← progress] at waiting
  exact List.mem_of_mem_take waiting

end Pill
