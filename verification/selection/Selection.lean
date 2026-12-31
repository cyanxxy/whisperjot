namespace Selection

-- SettingsStore.serviceChoice. `gguf` is the raw value TinyASR hides behind,
-- so that an older version stays offline after a downgrade.
inductive Stored where | missing | unknown | gguf | known (p : Nat) deriving DecidableEq
inductive Choice where | unset | unavailable | tiny | chosen (p : Nat) deriving DecidableEq

def gemini := 0
def gguf := 9

def choice (stored : Stored) (marker legacyKey : Bool) : Choice :=
  match marker, stored with
  | true, .gguf => .tiny
  | true, _ => .unavailable
  | false, .missing => if legacyKey then .chosen gemini else .unset
  | false, .unknown => .unavailable
  | false, .gguf => .chosen gguf
  | false, .known p => .chosen p

def permits : Choice → Bool
  | .tiny | .chosen _ => true
  | _ => false

theorem freshInstallNeverSends : permits (choice .missing false false) = false := rfl

theorem onlyAMissingChoiceAsksAboutTheKey (s : Stored) (marker a b : Bool)
    (h : s ≠ .missing ∨ marker = true) : choice s marker a = choice s marker b := by
  cases s <;> cases marker <;> simp_all [choice]

theorem unsetIsNotAnError (s : Stored) (marker key : Bool) :
    choice s marker key = .unset ↔ s = .missing ∧ marker = false ∧ key = false := by
  cases s <;> cases marker <;> cases key <;> simp [choice]

theorem unusableNeverSends (marker key : Bool) : permits (choice .unknown marker key) = false := by
  cases marker <;> rfl

-- The rule 0.3.5 recorded with: the picker default.
def pickerDefault (s : Stored) (marker : Bool) := choice s marker true
theorem controlPickerDefault : permits (pickerDefault .missing false) = true := rfl

end Selection
