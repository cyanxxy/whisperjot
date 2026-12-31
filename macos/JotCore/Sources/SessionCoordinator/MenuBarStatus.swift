// Copyright 2026 Google LLC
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

/// The first thing standing between the user and a working dictation key, in
/// the order they should fix it.
public enum SetupGap: Equatable, Sendable {
    /// Accessibility is not granted — the event tap cannot exist.
    case accessibility
    /// Granted for only the apps the user chose (macOS 27.3's "Choose Apps"):
    /// the key works, but dictating anywhere else cannot type.
    case accessibilitySomeApps
    /// Accessibility is granted but the tap is not running yet (mid-onboarding,
    /// or a start that failed and is being retried).
    case keyInactive
    case microphone
    case apiKey

    /// The menu-bar status line while this gap is open.
    public var message: String {
        switch self {
        // Named the way System Settings names it on THIS OS — the list was
        // renamed in macOS 27, and the point of the line is that the user can
        // find the row it is talking about.
        case .accessibility: return "Grant \(AccessibilityTrust.paneName) to enable the dictation key"
        case .accessibilitySomeApps: return "Dictation is limited to the apps you chose"
        case .keyInactive: return "Finish setup to enable the dictation key"
        case .microphone: return "Check microphone access to dictate"
        case .apiKey:
            // Names the service dictation is set to, so a Meta user is not
            // sent to paste a Gemini key — and an on-device one is told what it
            // is actually waiting for, which is never a key.
            guard let provider = SettingsStore().onboardingProvider else {
                return "Choose a service in Settings → Transcription"
            }
            switch provider {
            case .openRouter where provider.modelProblem != nil && KeychainStore.hasKey(.openRouter):
                return "Choose another \(provider.displayName) model in Settings → Transcription"
            case .microsoft where KeychainStore.hasKey(.microsoft):
                return "Check your Azure resource in Settings → Transcription"
            case .parakeet:
                return "Download the \(provider.displayName) model in Settings → Transcription"
            case .appleSpeech:
                return "Choose a language for \(provider.displayName) in Settings → Transcription"
            // Its display name is already "Local model", so "the … model"
            // would read "the Local model model".
            case .tinyASR:
                return "Choose and download a TinyASR language in Settings → Transcription"
            case .gguf:
                return "Choose a model in Settings → Transcription"
            case .gemini, .meta, .microsoft, .elevenLabs, .openAI, .xai, .openRouter:
                return "Add your \(provider.displayName) API key in Settings → Transcription"
            }
        }
    }

    /// The menu item that takes the user straight to the fix.
    public var fixTitle: String {
        switch self {
        case .accessibility: return "Set Up Typing…"
        case .accessibilitySomeApps: return "Open \(AccessibilityTrust.paneName)…"
        case .keyInactive: return "Check Shortcut Access…"
        case .microphone: return "Check Microphone…"
        case .apiKey:
            guard let provider = SettingsStore().onboardingProvider else { return "Choose a Service…" }
            switch provider {
            case .appleSpeech: return "Choose a Language…"
            case let local where local.isOnDevice: return "Download Model…"
            case .openRouter where provider.modelProblem != nil && KeychainStore.hasKey(.openRouter):
                return "Choose a Model…"
            case .microsoft where KeychainStore.hasKey(.microsoft): return "Check Azure Resource…"
            default: return "Add API Key…"
            }
        }
    }

    /// Granted in System Settings, which sends no callback — only polling (or
    /// noticing the user come back) finds out. The key arrives through Settings.
    public var isPermission: Bool { self != .apiKey }

    /// `hasAPIKey` is an autoclosure because it is a Keychain read: it is only
    /// paid when every permission is already in place.
    public static func first(
        accessibility: AccessibilityTrust.Grant,
        engineActive: Bool,
        microphoneAuthorized: Bool,
        hasAPIKey: @autoclosure () -> Bool
    ) -> SetupGap? {
        guard accessibility != .none else { return .accessibility }
        if !microphoneAuthorized { return .microphone }
        if !hasAPIKey() { return .apiKey }
        if !engineActive { return .keyInactive }
        return accessibility == .someApps ? .accessibilitySomeApps : nil
    }
}

/// Everything the menu bar shows, derived from one place so no writer can
/// paint over another. The icon and the status line used to be set by
/// whichever code ran last — so the coordinator's async `.idle` replay at
/// launch wiped the attention icon setup had just raised.
public struct MenuBarStatus: Equatable, Sendable {
    public enum Icon: Equatable, Sendable {
        case idle, listening, processing, attention
    }

    public var icon: Icon
    public var line: String
    /// A session is capturing and can be stopped from the menu.
    public var canStop: Bool
    /// Drives the menu's "fix it" item; nil hides it.
    public var gap: SetupGap?

    /// `.modelAccess`, said without guessing which setting caused it.
    /// Gemini's model and endpoint overrides are in Advanced; every other
    /// service's model and region live in Transcription.
    public static var modelRefusedLine: String { modelRefusedLine(for: SettingsStore().transcriptionProvider) }

    public static func modelRefusedLine(for provider: SettingsStore.TranscriptionProvider) -> String {
        let page = provider == .gemini ? "Advanced" : "Transcription"
        return "\(provider.displayName) refused the transcription model — check Settings → \(page)"
    }

    /// - Parameters:
    ///   - keyProblem: the last `.auth` / `.modelAccess` failure, held until a
    ///     dictation succeeds or the key changes — the toast is gone in seconds,
    ///     the problem is not.
    public static func derive(
        state: DictationState,
        gap: SetupGap?,
        keyProblem: DictationFailure?,
        keyName: String
    ) -> MenuBarStatus {
        switch state {
        case .warming, .recording(locked: false):
            return MenuBarStatus(icon: .listening, line: "Listening…", canStop: true, gap: gap)
        case .recording(locked: true):
            return MenuBarStatus(
                icon: .listening, line: "Hands-free — tap \(keyName) to stop", canStop: true, gap: gap
            )
        case .finalizing, .transcribing, .inserting:
            return MenuBarStatus(icon: .processing, line: "Transcribing…", canStop: false, gap: gap)
        case .idle, .done, .cancelled, .failed:
            if let gap, gap != .accessibilitySomeApps {
                return MenuBarStatus(icon: .attention, line: gap.message, canStop: false, gap: gap)
            }
            switch keyProblem {
            case .auth:
                return MenuBarStatus(
                    icon: .attention, line: "API key isn't working — check Settings → Transcription",
                    canStop: false, gap: gap
                )
            case .modelAccess:
                // Not "your key": the 403/404 behind this is as often the
                // model name, an endpoint override or the interactions surface
                // itself — all of which live in Advanced.
                return MenuBarStatus(
                    icon: .attention, line: Self.modelRefusedLine,
                    canStop: false, gap: gap
                )
            default:
                return MenuBarStatus(
                    icon: .idle, line: gap?.message ?? "Ready — hold \(keyName) to dictate", canStop: false, gap: gap
                )
            }
        }
    }
}
