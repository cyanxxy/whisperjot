import Continuation

/- One Gemini segment after language mapping and vocabulary sanitization.
   Screen means the combined terms differ from Dictionary alone. A rejected
   request can shed hints. Errors that cannot be fixed by changing the hints
   are terminal at this layer. -/
namespace Hints

inductive Terms where
  | combined | dictionary | bare
  deriving DecidableEq

inductive Mode where
  | smart | hinted | plain
  deriving DecidableEq

inductive Answer where
  | reject | ok | empty | incomplete | auth | quota | media
  deriving DecidableEq

structure Selection where
  own : Bool
  screen : Bool
  smart : Bool
  languages : Bool

abbrev Request := Terms × Mode

def modes (s : Selection) (second : Bool) : List Mode :=
  if s.smart && !(second && s.languages) then [.smart]
  else if s.languages then [.hinted, .plain] else [.plain]

def hinted (s : Selection) (second : Bool) : List Request :=
  let terms : List Terms := (if s.screen then [.combined] else []) ++
                            (if s.own then [.dictionary] else [])
  terms.flatMap fun t => (modes s second).map (fun m => (t,m))

def choices (s : Selection) (second : Bool) : List Request :=
  hinted s second ++ (modes s second).map (fun m => (.bare,m))

structure Result where
  calls : List Request
  answer : Answer
  blocked : Bool

def success : Answer → Bool
  | .ok | .incomplete | .empty => true
  | _ => false

-- Response scripts contain one already-classified result per combination.
def attempt (own : Bool) : List Request → List Answer → Result
  | [], _ | _, [] => ⟨[], .reject, false⟩
  | q :: qs, a :: rs =>
    if a = .reject && !qs.isEmpty then
      let later := attempt own qs rs
      {later with calls := q :: later.calls}
    else ⟨[q], a, own && q.1 == .bare && success a⟩

def run (s : Selection) (first retry : List Answer) : Result :=
  let a := attempt s.own (choices s false) first
  if a.answer = .empty then
    let b := attempt s.own (choices s true) retry
    ⟨a.calls ++ b.calls, b.answer, a.blocked || b.blocked⟩
  else a

theorem distinct (s : Selection) (again : Bool) : (choices s again).Nodup := by
  obtain ⟨d,w,m,l⟩ := s
  cases d <;> cases w <;> cases m <;> cases l <;> cases again <;> decide

theorem sixChoices (s : Selection) (again : Bool) : (choices s again).length ≤ 6 := by
  obtain ⟨d,w,m,l⟩ := s
  cases d <;> cases w <;> cases m <;> cases l <;> cases again <;> decide

theorem noEmptyLanguageRetry (s : Selection) (unmapped : s.languages = false) :
    choices s true = choices s false := by simp [choices, hinted, modes, unmapped]

theorem smartFirst (s : Selection) (smart : s.smart) (q : Request) (used : q ∈ choices s false) :
    q.2 = .smart := by
  simp [choices, hinted, modes, smart] at used; grind

theorem order (own : Bool) (qs : List Request) (rs : List Answer) :
    (attempt own qs rs).calls <+: qs := by
  induction qs generalizing rs with
  | nil => simp [attempt]
  | cons q qs ih =>
    cases rs with
    | nil => simp [attempt]
    | cons a rs =>
      rw [attempt]; split
      · simpa using ih rs
      · exact ⟨qs, rfl⟩

theorem noRepeats (s : Selection) (again : Bool) (rs : List Answer) :
    (attempt s.own (choices s again) rs).calls.Nodup :=
  List.Pairwise.sublist (order _ _ _).sublist (distinct s again)

theorem noHintFix (own : Bool) (q : Request) (qs : List Request) (a : Answer) (rs : List Answer)
    (terminal : a = .media ∨ a = .quota ∨ a = .auth) :
    attempt own (q :: qs) (a :: rs) = ⟨[q], a, false⟩ := by
  rcases terminal with h | h | h <;> subst a <;> simp [attempt, success]

theorem suppressionEvidence (own : Bool) (qs : List Request) (rs : List Answer)
    (suppressed : (attempt own qs rs).blocked) :
    own ∧ success (attempt own qs rs).answer ∧
      ∃ q, (attempt own qs rs).calls.getLast? = some q ∧ q.1 = .bare := by
  induction qs generalizing rs with
  | nil => simp [attempt] at suppressed
  | cons q qs ih =>
    cases rs with
    | nil => simp [attempt] at suppressed
    | cons a rs =>
      rw [attempt] at suppressed ⊢
      split at suppressed
      · rename_i h
        obtain ⟨nonempty, ok, last, found, bare⟩ := ih rs suppressed
        rw [ite_eq_left h]
        exact ⟨nonempty, ok, last, by simp [List.getLast?_cons, found], bare⟩
      · rename_i h
        rw [ite_eq_right h]
        simp at suppressed
        exact ⟨suppressed.1.1, suppressed.2, q, rfl, suppressed.1.2⟩

theorem onlyAfterDictionaryRefusal (s : Selection) (again : Bool) (rs : List Answer)
    (blocked : (attempt s.own (choices s again) rs).blocked) :
    ∃ m, (Terms.dictionary, m) ∈ (attempt s.own (choices s again) rs).calls := by
  obtain ⟨own, _, last, found, bare⟩ := suppressionEvidence _ _ _ blocked
  have pref := order s.own (choices s again) rs
  have mem := List.mem_of_getLast? found
  have prior : hinted s again <+: choices s again := List.prefix_append _ _
  rcases List.prefix_or_prefix_of_prefix pref prior with early | enough
  · have invalid := early.subset mem
    simp [hinted] at invalid; grind
  · have dict : ∃ m, (Terms.dictionary, m) ∈ hinted s again := by
      simp [hinted, own, modes]
      split
      · exact ⟨.smart, by simp⟩
      · exact ⟨.plain, by split <;> simp⟩
    obtain ⟨m, used⟩ := dict
    exact ⟨m, enough.subset used⟩

-- An edit restores hints because suppression is keyed on the exact
-- sanitized Dictionary alone, independent of the current window.
def suppressed (own : List Nat) (blocked : Option (List Nat)) :=
  !own.isEmpty && blocked == some own

theorem restoredOnEdit (before after : List Nat) (changed : before ≠ after) :
    suppressed after (some before) = false := by simp [suppressed, changed]

-- Each hint combination can spend five continuation rounds. Each round
-- has at most one inline resend. The outer transient retry and second
-- chance can each start one additional stage.
def uploads (budget : Nat) (script : Request → List Continuation.Round) (qs : List Request) : Nat :=
  (qs.map (fun q => (Continuation.run 5 budget none [] (script q)).1.length * 2)).sum

theorem uploadBound (budget : Nat) (script : Request → List Continuation.Round) (qs : List Request) :
    uploads budget script qs ≤ qs.length * 10 := by
  induction qs with
  | nil => simp [uploads]
  | cons q qs ih =>
    have := Continuation.bounded 5 budget none [] (script q)
    simp [uploads] at *
    omega

theorem composedBound (budget : Nat) (s : Selection) (again : Bool) (rs : List Answer)
    (script : Request → List Continuation.Round) :
    uploads budget script (attempt s.own (choices s again) rs).calls ≤ 60 := by
  have bound := (order s.own (choices s again) rs).length_le
  have size := sixChoices s again
  have := uploadBound budget script (attempt s.own (choices s again) rs).calls
  omega

end Hints
