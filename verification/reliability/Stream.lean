import Delivery

/- PCMRing and the single sender in LiveTranscriptionSession. Every
   nonempty append has an opaque identity and positive length. The
   sender can suspend while new audio queues behind its drained batch. -/
namespace Stream

structure Packet where
  id : Nat
  extra : Nat -- bytes after the first

def bytes : List Packet → Nat
  | [] => 0
  | p :: ps => p.extra + 1 + bytes ps

theorem appendBytes (xs ys : List Packet) : bytes (xs ++ ys) = bytes xs + bytes ys := by
  induction xs <;> simp_all [bytes, Nat.add_assoc]

theorem emptyExactly (xs : List Packet) : bytes xs = 0 ↔ xs = [] := by
  cases xs <;> simp [bytes] <;> omega

def trim (cap : Nat) : List Packet → List Packet
  | [] => []
  | p :: ps => if bytes (p :: ps) ≤ cap then p :: ps else trim cap ps

theorem capacity (cap : Nat) (xs : List Packet) : bytes (trim cap xs) ≤ cap := by
  induction xs with
  | nil => simp [trim, bytes]
  | cons p ps ih => rw [trim]; split <;> assumption

theorem latestSuffix (cap : Nat) (xs : List Packet) : trim cap xs <:+ xs := by
  induction xs with
  | nil => simp [trim]
  | cons p ps ih =>
    rw [trim]; split
    · simp
    · obtain ⟨before, h⟩ := ih
      exact ⟨p :: before, by simp [h]⟩

theorem maximalSuffix (cap : Nat) (xs ys : List Packet) (fits : bytes ys ≤ cap) :
    ys <:+ trim cap (xs ++ ys) := by
  induction xs with
  | nil => cases ys <;> simp [trim, fits]
  | cons p ps ih =>
    rw [List.cons_append, trim]; split
    · exact ⟨p :: ps, rfl⟩
    · exact ih

theorem noEviction (cap : Nat) (xs : List Packet) :
    bytes (trim cap xs) = bytes xs ↔ bytes xs ≤ cap := by
  constructor
  · intro h; rw [← h]; exact capacity cap xs
  · intro h; cases xs <;> simp [trim, h]

structure Buffer where
  disk : List Packet := []
  sent : List Packet := []
  flying : List Packet := []
  ring : List Packet := []
  evicted : Nat := 0
  failed : Nat := 0

inductive Event where
  | append (p : Packet) | drain | accept | fail

def step (cap : Nat) (s : Buffer) : Event → Buffer
  | .append p =>
    let all := s.ring ++ [p]
    let kept := trim cap all
    {s with disk := s.disk ++ [p], ring := kept, evicted := s.evicted + (bytes all - bytes kept)}
  | .drain =>
    if s.flying.isEmpty then {s with flying := s.ring, ring := []} else s
  | .accept => match s.flying with
    | [] => s
    | p :: ps => {s with sent := s.sent ++ [p], flying := ps}
  | .fail => {s with flying := [], failed := s.failed + bytes s.flying}

def accounts (cap : Nat) (s : Buffer) : Prop :=
  bytes s.ring ≤ cap ∧
  bytes s.disk = bytes s.sent + bytes s.flying + bytes s.ring + s.evicted + s.failed ∧
  (s.evicted + s.failed = 0 → s.disk = s.sent ++ s.flying ++ s.ring)

theorem appendSafe (cap : Nat) (s : Buffer) (p : Packet) (h : accounts cap s) :
    accounts cap (step cap s (.append p)) := by
  let all := s.ring ++ [p]
  obtain ⟨before, pre⟩ := latestSuffix cap all
  have count := congrArg bytes pre
  rw [appendBytes] at count
  have total : bytes all = bytes s.ring + bytes [p] := appendBytes _ _
  obtain ⟨_, balance, order⟩ := h
  refine ⟨capacity cap all, ?_, ?_⟩
  · change bytes (s.disk ++ [p]) = bytes s.sent + bytes s.flying + bytes (trim cap all) +
      (s.evicted + (bytes all - bytes (trim cap all))) + s.failed
    rw [appendBytes]
    omega
  · change s.evicted + (bytes all - bytes (trim cap all)) + s.failed = 0 →
      s.disk ++ [p] = s.sent ++ s.flying ++ trim cap all
    intro intact
    have noneLost := (emptyExactly before).mp (by omega)
    rw [noneLost, List.nil_append] at pre
    rw [order (by omega), pre, List.append_assoc]

theorem stepSafe (cap : Nat) (s : Buffer) (e : Event) (h : accounts cap s) :
    accounts cap (step cap s e) := by
  cases e with
  | append p => exact appendSafe cap s p h
  | drain =>
    rw [step]; split
    · rename_i empty
      simp only [List.isEmpty_iff] at empty
      simp [accounts, empty, bytes] at *
      grind
    · exact h
  | accept =>
    cases flying : s.flying with
    | nil => simpa [step, flying] using h
    | cons p ps =>
      simp [accounts, step, flying, appendBytes, bytes, List.append_assoc] at *
      grind
  | fail =>
    obtain ⟨bound, balance, order⟩ := h
    simp [accounts, step, bytes, bound]
    have := emptyExactly s.flying
    grind

theorem conservation (cap : Nat) (events : List Event) :
    accounts cap (events.foldl (step cap) {}) := by
  suffices ∀ s, accounts cap s → accounts cap (events.foldl (step cap) s) from
    this {} (by simp [accounts, bytes])
  induction events with
  | nil => exact fun _ h => h
  | cons e xs ih => exact fun s h => ih _ (stepSafe cap s e h)

theorem exactDelivery (cap : Nat) (s : Buffer) (h : accounts cap s)
    (matchBytes : bytes s.sent = bytes s.disk) :
    s.ring = [] ∧ s.flying = [] ∧ s.failed = 0 ∧ s.evicted = 0 ∧ s.disk = s.sent := by
  obtain ⟨_, balance, order⟩ := h
  have q := (emptyExactly s.ring).mp (by omega)
  have f := (emptyExactly s.flying).mp (by omega)
  have same := order (by omega)
  simp [q, f] at same
  exact ⟨q, f, by omega, by omega, same⟩

theorem lossPermanent (cap : Nat) (s : Buffer) (xs : List Event) :
    let later := xs.foldl (step cap) s
    s.failed + s.evicted ≤ later.failed + later.evicted := by
  induction xs generalizing s with
  | nil => simp
  | cons e xs ih =>
    apply Nat.le_trans _ (ih (step cap s e))
    cases e <;> simp [step] <;> split <;> simp <;> omega

theorem promotionOrdered (cap frames : Nat) (xs : List Event) (empty plausible speech : Bool) :
    let s := xs.foldl (step cap) {}
    bytes s.disk = frames * 2 →
    Delivery.useBatch (Delivery.reconcile frames (bytes s.sent) empty plausible speech) = false →
    s.disk = s.sent ∧ s.evicted = 0 ∧ s.failed = 0 := by
  intro s disk promoted
  rw [Delivery.wholeAudio] at promoted
  obtain ⟨_, _, fail, lost, same⟩ := exactDelivery cap s (conservation cap xs) (by omega)
  exact ⟨same, lost, fail⟩

end Stream
