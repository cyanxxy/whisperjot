// Copyright 2026 Mansour Damanpak
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation

/// The ordered steps of the first-launch setup wizard.
///
/// `howTo` comes before `globeKey` so the user picks their dictation key
/// *before* the wizard decides whether the Globe-key conflict screen applies.
public enum OnboardingStep: String, CaseIterable, Equatable, Sendable {
    case welcome
    case apiKey
    case microphone
    case accessibility
    case howTo
    case globeKey
    case tryIt
    case done

    /// Zero-based position in the wizard (progress dots and `jot://onboarding/<n>`).
    public var index: Int {
        Self.allCases.firstIndex(of: self) ?? 0
    }

    public static func at(index: Int) -> OnboardingStep? {
        guard allCases.indices.contains(index) else { return nil }
        return allCases[index]
    }
}

/// First-launch setup rules: when the wizard opens, how steps advance and
/// resume, and what Try It reports.
public enum OnboardingPolicy {
    /// Only until setup has been finished once. After that a missing permission
    /// or key is the menu bar's to say (`SetupGap`), with a fix one click away:
    /// a lost Accessibility grant used to bring the whole wizard back from its
    /// welcome screen at every launch.
    ///
    /// Getting past the Accessibility step counts as finishing it too: "Set up
    /// later" moves on to the key picker rather than closing the wizard, so a
    /// user who skips the grant and then closes the window must not get the
    /// wizard back at every launch either.
    public static func presentsAtLaunch(
        completed: Bool,
        savedStep: OnboardingStep,
        hasTranscriptionKey: Bool,
        microphoneAuthorized: Bool,
        accessibilityTrusted: Bool
    ) -> Bool {
        guard !completed, savedStep.index <= OnboardingStep.accessibility.index else { return false }
        return !hasTranscriptionKey || !microphoneAuthorized || !accessibilityTrusted
    }

    // MARK: - Flow & resumption

    /// Whether the Globe-key conflict screen applies for the chosen hotkey.
    public static func needsGlobeKeyStep(hotkeyKey: HotkeyKey, globeKeyConflicts: Bool) -> Bool {
        hotkeyKey == .fn && globeKeyConflicts
    }

    /// Next step after `step`. Skipping Accessibility ("Set up later") calls
    /// this too so setup still reaches the dictation-key picker and `done`
    /// (login items) rather than terminating early.
    public static func nextStep(
        after step: OnboardingStep,
        hotkeyKey: HotkeyKey,
        globeKeyConflicts: Bool
    ) -> OnboardingStep {
        let all = OnboardingStep.allCases
        guard let i = all.firstIndex(of: step), i + 1 < all.count else { return .done }
        let next = all[i + 1]
        if next == .globeKey, !needsGlobeKeyStep(hotkeyKey: hotkeyKey, globeKeyConflicts: globeKeyConflicts) {
            return .tryIt
        }
        return next
    }

    /// Steps preceding `step`, used to seed the Back stack when setup reopens
    /// mid-way so the user can always return to the service or mic screens.
    public static func initialBackStack(
        before step: OnboardingStep,
        hotkeyKey: HotkeyKey,
        globeKeyConflicts: Bool
    ) -> [OnboardingStep] {
        let includeGlobe = needsGlobeKeyStep(hotkeyKey: hotkeyKey, globeKeyConflicts: globeKeyConflicts)
        var stack: [OnboardingStep] = []
        for candidate in OnboardingStep.allCases {
            if candidate == step { break }
            if candidate == .globeKey, !includeGlobe { continue }
            stack.append(candidate)
        }
        return stack
    }

    public static let savedStepKey = "onboarding.screen"

    /// Pre-reorder integer indices (`globeKey` used to sit at 4 and `howTo` at
    /// 5) so an unfinished session saved by an earlier build still resumes on
    /// the right screen.
    private static let legacyOrder: [OnboardingStep] = [
        .welcome, .apiKey, .microphone, .accessibility, .globeKey, .howTo, .tryIt, .done,
    ]

    public static func savedStep(in defaults: UserDefaults = .standard) -> OnboardingStep {
        guard let stored = defaults.object(forKey: savedStepKey) else { return .welcome }
        if let name = stored as? String, let step = OnboardingStep(rawValue: name) {
            return step
        }
        if let index = stored as? Int, legacyOrder.indices.contains(index) {
            return legacyOrder[index]
        }
        return .welcome
    }

    public static func saveStep(_ step: OnboardingStep, in defaults: UserDefaults = .standard) {
        defaults.set(step.rawValue, forKey: savedStepKey)
    }

    public static func forgetSavedStep(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: savedStepKey)
    }

    // MARK: - Try It

    public enum MicrophoneAccess: Equatable, Sendable {
        case authorized
        case notGranted
        case restricted
    }

    /// Why dictating on the Try It screen cannot work yet, or nil when ready.
    public static func tryItBlocker(
        accessibilityTrusted: Bool,
        accessibilityPaneName: String,
        microphoneAccess: MicrophoneAccess,
        hasTranscriptionService: Bool,
        downloadingModelName: String? = nil
    ) -> String? {
        if !accessibilityTrusted {
            return "The dictation key is off until \(accessibilityPaneName) is granted. Go back to grant it, or finish and grant it from the menu bar."
        }
        switch microphoneAccess {
        case .authorized:
            break
        case .restricted:
            return "Microphone access is restricted on this Mac by a managed setting, so nothing can be heard."
        case .notGranted:
            return "The microphone isn't allowed yet, so nothing can be heard. Go back to the mic step to turn it on."
        }
        if !hasTranscriptionService {
            if let downloadingModelName {
                return "Still downloading \(downloadingModelName) — wait for it to finish, or finish setup and dictate once it's ready."
            }
            return "No transcription service is ready yet, so a dictation is saved to History instead of typed. Go back to set one up, or add it later in Settings."
        }
        return nil
    }

    public static let tryItScript = "Let's schedule the meeting for 1pm — actually, no, make it 2pm."

    public enum TryItOutcome: Equatable, Sendable {
        case none
        case celebrated
        case reveal(raw: String, clean: String)
    }

    /// Decides whether the latest History entry qualifies as a Try It dictation,
    /// and whether to show the before/after cleanup card or the plain celebration.
    public static func tryItOutcome(
        rawTranscript: String?,
        cleanedTranscript: String?,
        startedAt: Date,
        appearedAt: Date,
        script: String = tryItScript
    ) -> TryItOutcome {
        guard startedAt >= appearedAt,
              let clean = cleanedTranscript,
              !clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .none
        }
        if let raw = rawTranscript {
            let normRaw = normalizedForComparison(raw)
            if !normRaw.isEmpty, normRaw != normalizedForComparison(clean) {
                return .reveal(raw: raw, clean: clean)
            }
        }
        if matchedTryItScript(clean), clean.count < script.count {
            return .reveal(raw: script, clean: clean)
        }
        return .celebrated
    }

    private static func matchedTryItScript(_ cleaned: String) -> Bool {
        let norm = normalizedForComparison(cleaned)
        guard norm.split(separator: " ").count >= 3 else { return false }
        return norm.contains("2pm") || norm.contains("2 pm")
    }

    private static func normalizedForComparison(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
