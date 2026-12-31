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

    /// Zero-based position in the wizard.
    public var index: Int {
        Self.allCases.firstIndex(of: self) ?? 0
    }

    public static func at(index: Int) -> OnboardingStep? {
        guard allCases.indices.contains(index) else { return nil }
        return allCases[index]
    }

    /// The step a `whisperjot://onboarding/<step>` link names: its name
    /// (`tryIt`), which survives a reorder, or its position.
    public init?(deepLink: String) {
        if let named = Self(rawValue: deepLink) {
            self = named
        } else if let index = Int(deepLink), let step = Self.at(index: index) {
            self = step
        } else {
            return nil
        }
    }
}

/// First-launch setup rules: when the wizard opens, how steps advance and
/// resume, and what Try It reports.
public enum OnboardingPolicy {
    /// Permissions and credentials can outlive a copy of the app. Neither
    /// proves that this person has seen the wizard or finished choosing a key.
    public static func launchStep(
        completed: Bool, savedStep: OnboardingStep, accessibilityTrusted: Bool, newInstallation: Bool
    ) -> OnboardingStep? {
        if completed { return newInstallation ? .welcome : nil }
        // "Set up later" on the typing screen is a deliberate deferral.
        if savedStep.index > OnboardingStep.accessibility.index && !accessibilityTrusted {
            return newInstallation ? .welcome : nil
        }
        return savedStep
    }

    /// The bundle directory survives relaunch and a Finder rename. Installer
    /// replaces it on reinstall. A different build is a regular update, which
    /// should stay quiet for someone who already finished setup.
    public static func recordInstallation(
        at bundleURL: URL, build: String, in defaults: UserDefaults = .standard
    ) -> Bool {
        // Foundation FileAttributeKey.systemFileNumber and UserDefaults,
        // checked 2026-12-30. Persist only the local file number and build.
        let key = "onboarding.installation"
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: bundleURL.path)
            guard let number = attributes[.systemFileNumber] as? NSNumber else { return false }
            let previous = defaults.dictionary(forKey: key)
            let current = ["build": build, "file": number.stringValue]
            if previous as? [String: String] == current { return false }
            defaults.set(current, forKey: key)
            // Builds predating this marker may have inherited a completion
            // flag from a development copy. Offer setup once on this install.
            return previous == nil || previous?["build"] as? String == build
        } catch {
            Log.session.error("Couldn’t identify the installed app for setup: \(error)")
            return false
        }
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

    /// The steps this user's wizard goes through, for the progress list: the
    /// Globe key screen only when it applies, or while it is showing (fixing
    /// the conflict there must not pull its own dot out from under it).
    public static func visibleSteps(
        current: OnboardingStep,
        hotkeyKey: HotkeyKey,
        globeKeyConflicts: Bool
    ) -> [OnboardingStep] {
        let includeGlobe = current == .globeKey
            || needsGlobeKeyStep(hotkeyKey: hotkeyKey, globeKeyConflicts: globeKeyConflicts)
        return OnboardingStep.allCases.filter { $0 != .globeKey || includeGlobe }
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

    /// Repairs go back to the screen that asked for them. Replaying all
    /// intervening steps would reopen the microphone after a service edit.
    public struct Navigation: Equatable, Sendable {
        public private(set) var current: OnboardingStep
        public private(set) var furthest: OnboardingStep
        private var stack: [OnboardingStep]
        private var repairing = false

        public init(start: OnboardingStep, key: HotkeyKey, conflict: Bool) {
            current = start
            furthest = start
            stack = initialBackStack(before: start, hotkeyKey: key, globeKeyConflicts: conflict)
        }

        public var canGoBack: Bool { !stack.isEmpty }

        /// A permission change may require Quit & Reopen. Restore the
        /// checklist that requested the repair with its remaining gaps.
        public var resumeStep: OnboardingStep { repairing ? (stack.last ?? current) : current }

        public mutating func advance(from source: OnboardingStep, key: HotkeyKey, conflict: Bool) {
            guard current == source, current != .done else { return }
            if repairing {
                back()
                return
            }
            stack.append(current)
            show(nextStep(after: current, hotkeyKey: key, globeKeyConflicts: conflict))
        }

        public mutating func back() {
            guard let previous = stack.popLast() else { return }
            repairing = false
            show(previous)
        }

        public mutating func repair(_ step: OnboardingStep) {
            guard current == .tryIt || current == .done,
                  step == .microphone || step == .accessibility || step == .apiKey else { return }
            stack.append(current)
            repairing = true
            show(step)
        }

        public mutating func jump(to step: OnboardingStep, key: HotkeyKey, conflict: Bool) {
            guard step != current else { return }
            stack = initialBackStack(before: step, hotkeyKey: key, globeKeyConflicts: conflict)
            repairing = false
            show(step)
        }

        private mutating func show(_ step: OnboardingStep) {
            if step.index > furthest.index { furthest = step }
            current = step
        }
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

    /// Selecting a service can happen before either permission screen. A
    /// settings write must never start listening to shortcuts on its own.
    public static func canEnableShortcut(
        accessibility: AccessibilityTrust.Grant, microphoneAuthorized: Bool
    ) -> Bool {
        accessibility != .none && microphoneAuthorized
    }

    /// One slow tap must not block the main thread on every two-second
    /// permission poll. Two early retries, then at most one per minute.
    public struct ShortcutBackoff {
        private var retryAt: ContinuousClock.Instant?
        private var failures = 0
        private var posting = false

        public init() {}

        public mutating func permitsStart(canPost: Bool, now: ContinuousClock.Instant = .now) -> Bool {
            if canPost != posting {
                self = Self()
                posting = canPost
            }
            return retryAt.map { now >= $0 } ?? true
        }

        // ContinuousClock.Instant.advanced(by:), Apple, 2026-12-31.
        public mutating func timedOut(at now: ContinuousClock.Instant = .now) {
            let delay = failures == 0 ? 5 : failures == 1 ? 15 : 60
            retryAt = now.advanced(by: .seconds(delay))
            failures = min(failures + 1, 2)
        }
    }

    /// One attempt per grant, plus one if posting permission arrives later.
    /// The time belongs to that attempt, even after a long visit to Settings.
    public struct ShortcutRepair {
        public enum Action: Equatable { case none, start, stop }

        private var attemptedAt: ContinuousClock.Instant?
        private var observedPosting = false

        public init() {}

        public mutating func observe(
            from source: OnboardingStep, current: OnboardingStep?,
            atRest: Bool, active: Bool, authorized: Bool, canPost: Bool,
            retry: Bool = false, now: ContinuousClock.Instant = .now
        ) -> Action {
            guard current == source, atRest else { return .none }
            guard authorized, !active else {
                attemptedAt = nil
                observedPosting = false
                return active && !authorized ? .stop : .none
            }
            guard source == .accessibility || source == .tryIt || source == .done else { return .none }
            let gainedPosting = canPost && !observedPosting
            observedPosting = canPost
            guard retry || attemptedAt == nil || gainedPosting else { return .none }
            attemptedAt = now
            return .start
        }

        public func isStarting(at now: ContinuousClock.Instant = .now) -> Bool {
            guard let attemptedAt else { return false }
            return now - attemptedAt < .seconds(2)
        }
    }

    /// The practice screen and final checklist share one next action.
    /// A missing mic also keeps the shortcut off, so handle that first.
    public static func repairStep(
        accessibility: AccessibilityTrust.Grant,
        dictationKeyLive: Bool,
        microphoneAccess: MicrophoneAccess,
        hasTranscriptionService: Bool
    ) -> OnboardingStep? {
        guard accessibility != .none else { return .accessibility }
        guard microphoneAccess == .authorized else { return .microphone }
        // Match SetupGap.first when the service and shortcut both need work.
        guard hasTranscriptionService else { return .apiKey }
        guard dictationKeyLive else { return .accessibility }
        return nil
    }

    /// A scoped grant is valid. The tap itself tells us whether the key
    /// works, independently of the permission to type in a selected app.
    public static func tryItBlocker(
        accessibility: AccessibilityTrust.Grant,
        accessibilityPaneName: String,
        dictationKeyLive: Bool,
        microphoneAccess: MicrophoneAccess,
        hasTranscriptionService: Bool,
        downloadingModelName: String? = nil
    ) -> String? {
        switch repairStep(accessibility: accessibility, dictationKeyLive: dictationKeyLive,
                          microphoneAccess: microphoneAccess, hasTranscriptionService: hasTranscriptionService) {
        case .accessibility:
            if accessibility == .none {
                return "Enable typing in \(accessibilityPaneName) to use the dictation key."
            }
            return "Typing is allowed, but the dictation key hasn’t started. Check shortcut access."
        case .microphone:
            return microphoneAccess == .restricted
                ? "A managed setting blocks microphone access on this Mac."
                : "Allow microphone access to try dictation."
        case .apiKey:
            if let downloadingModelName {
                return "Still downloading \(downloadingModelName). You can finish setup while it downloads."
            }
            return "Choose a transcription service or finish setting up your current one."
        default:
            return nil
        }
    }

    /// Only a new delivery to the practice box can demonstrate success.
    /// A later retry or words inserted into a different app stay in History.
    public static func practiceMatches(
        target: String?, appID: String?, transcript: String?, field: String
    ) -> Bool {
        guard let appID, target == appID, let words = transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
              !words.isEmpty else { return false }
        return field.contains(words)
    }

    public static let tryItScript = "Let's schedule the meeting for 1pm — actually, no, make it 2pm."

    public enum TryItOutcome: Equatable, Sendable {
        case none
        case celebrated
        case reveal(raw: String, clean: String)
    }

    /// Choose the cleanup card or a plain celebration for a matched delivery.
    /// The card's "You said" is only ever the raw transcript: with none, it
    /// celebrates rather than put the script in the user's mouth.
    public static func tryItOutcome(
        rawTranscript: String?,
        cleanedTranscript: String?
    ) -> TryItOutcome {
        guard let clean = cleanedTranscript,
              !clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .none
        }
        if let raw = rawTranscript {
            let normRaw = normalizedForComparison(raw)
            if !normRaw.isEmpty, normRaw != normalizedForComparison(clean) {
                return .reveal(raw: raw, clean: clean)
            }
        }
        return .celebrated
    }

    private static func normalizedForComparison(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
