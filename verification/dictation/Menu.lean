import Batch

namespace Menu
open Session Feedback

inductive Grant where
  | denied | someApps | allApps
  deriving DecidableEq

inductive Gap where
  | accessibility | accessibilitySomeApps | microphone | apiKey | keyInactive
  deriving DecidableEq

-- The second field observes evaluation of the lazy key lookup.
def setup (grant : Grant) (active mic key : Bool) : Option Gap × Bool :=
  if grant = .denied then (some .accessibility, false)
  else if !mic then (some .microphone, false)
  else if !key then (some .apiKey, true)
  else if !active then (some .keyInactive, true)
  else (if grant = .someApps then some .accessibilitySomeApps else none, true)

theorem keyLookup (g : Grant) (active mic key : Bool) :
    (setup g active mic key).2 ↔ g ≠ .denied ∧ mic := by
  cases g <;> cases mic <;> cases key <;> cases active <;> decide

theorem ready (g : Grant) (active mic key : Bool) :
    (setup g active mic key).1 = none ↔ g = .allApps ∧ active ∧ mic ∧ key := by
  cases g <;> cases mic <;> cases key <;> cases active <;> decide

theorem scopedLast (g : Grant) (active mic key : Bool) :
    (setup g active mic key).1 = some .accessibilitySomeApps ↔
      g = .someApps ∧ active ∧ mic ∧ key := by
  cases g <;> cases mic <;> cases key <;> cases active <;> decide

inductive Icon where
  | idle | listening | processing | attention

inductive Line where
  | listen (locked : Bool) | processing | setupGap (gap : Gap) | diagnosis (problem : Problem)

structure Status where
  icon : Icon
  line : Line
  canStop : Bool

def display (s : State) (gap : Option Gap) (p : Problem) : Status :=
  match s with
  | .warming => ⟨.listening, .listen false, true⟩
  | .recording locked => ⟨.listening, .listen locked, true⟩
  | .finalizing | .transcribing | .inserting => ⟨.processing, .processing, false⟩
  | _ =>
    match gap with
    | some g => ⟨if g = .accessibilitySomeApps then .idle else .attention, .setupGap g, false⟩
    | none => ⟨match p with | .clear => .idle | _ => .attention, .diagnosis p, false⟩

/-- Stop is offered exactly when the reducer would accept the command. -/
theorem stopExactly (s : State) (g : Option Gap) (p : Problem) :
    (display s g p).canStop ↔ step s .finalize = some .finalizing := by
  cases s <;> cases g <;> simp [display, step]

theorem pillAgreement (s : State) (g : Option Gap) (p : Problem) :
    ((display s g p).line = .processing ↔ present s = .processing) ∧
    (∀ locked, (display s g p).line = .listen locked ↔ present s = .listening locked) := by
  cases s <;> cases g <;> simp [display, present] <;> split <;> simp_all

theorem gapPriority (s : State) (g : Gap) (p : Problem) (rest : s = .idle ∨ terminal s) :
    (display s (some g) p).line = .setupGap g ∧
    ((display s (some g) p).icon = .attention ↔ g ≠ .accessibilitySomeApps) := by
  cases s <;> simp_all [terminal, display] <;> split <;> simp_all

-- Capture ownership in HotkeySessionSync is independent of the menu.
def capturing : State → Bool
  | .warming | .recording _ => true
  | _ => false

def endKeys (previous observed live : State) : Bool :=
  capturing previous && !capturing observed && !capturing live

/-- An old notification cannot reset the keys of a new stoppable session. -/
theorem staleNotification (previous observed live : State) (g : Option Gap) (p : Problem)
    (canStop : (display live g p).canStop) :
    endKeys previous observed live = false := by
  rw [stopExactly] at canStop
  cases live <;> simp_all [step, endKeys, capturing]

theorem releaseEndsKeys (s : State) (g : Option Gap) (p : Problem)
    (stoppable : (display s g p).canStop) :
    endKeys s .finalizing .finalizing = true ∧
    (display .finalizing g p).canStop = false := by
  rw [stopExactly] at stoppable
  cases s <;> simp_all [step, endKeys, capturing, display]

/-- A queued second attempt must not erase the previous key diagnosis.
    Between setup changes it reappears after the active processing line. -/
theorem offlineDiagnosis (n : Nat) (quiet : Bool) (v : Batch.Detector) (d : Bool)
    (a : Batch.Answer) (allowed : v ≠ .no) (again : Batch.retry n d a) (old : Problem) :
    let e := Delivery.event (Batch.run n quiet v d a .offline).result
    let s := Session.run .transcribing [e]
    present s = .queued ∧ (display s none (history old .transcribing [e])).line = .diagnosis old := by
  have queued := Batch.offlineStable n quiet v d a allowed again [] (by simp)
  simp only [Session.run] at queued
  cases h : step .transcribing (Delivery.event (Batch.run n quiet v d a .offline).result)
    <;> simp_all [Session.run, history, present, display, remember]

end Menu
