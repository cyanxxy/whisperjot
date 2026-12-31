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

import SwiftUI

// Inert settings feed the real menu projection and failure copy. Never
// inspect the host's accessibility grant, keychain, or microphone.
public enum AccessibilityTrust {
    public enum Grant { case none, someApps, allApps }
    static let paneName = "Accessibility"
}

enum KeychainStore {
    enum Account { case microsoft, openRouter }
    static func hasKey(_ account: Account) -> Bool { false }
}

public struct SettingsStore {
    public typealias TranscriptionProvider = Provider
    public enum Provider: Sendable {
        case gemini, meta, microsoft, elevenLabs, openAI, xai, openRouter, parakeet, appleSpeech, gguf, tinyASR
        var isOnDevice: Bool { [.parakeet, .appleSpeech, .gguf, .tinyASR].contains(self) }
        var displayName: String { self == .openAI ? "OpenAI" : "Fixture" }
        var modelProblem: String? { nil }
    }
    let transcriptionProvider = Provider.gemini
    var onboardingProvider: Provider? { transcriptionProvider }
    func isProviderReady(_ provider: Provider) -> Bool { true }
    struct Key { let displayName = "Fn" }
    let hotkeyKey = Key()
}

enum TranscriptionError: Error {
    struct Budget { let guidance: String }
    case openRouterLimit(Budget, Date?), accountAction, auth, modelUnavailable, rateLimitedDaily
}

enum RetryQueue {
    enum DrainTrigger { case apiKeyChanged, transcriptionConfigChanged }
    /* outcomes */
}

/* service types */

@MainActor final class ServiceMonitor {
    typealias Provider = SettingsStore.Provider
    struct Sources {
        var version: UUID?
        func provider() -> SettingsStore.Provider? { .gemini }
        func credentialVersion(_ provider: SettingsStore.Provider) -> UUID? { version }
        func configuration(_ provider: SettingsStore.Provider) -> String { "" }
    }
    private var sources = Sources()
    func replaceKey() { sources.version = UUID() }
    private var corrections = ServiceCorrections(.init(provider: .gemini, ready: true))
    /* service results */
}

extension HUD {
    private static func failureHint(_ failure: DictationFailure) -> String {
        switch failure {
        case .audio: "Mic didn't start"
        case .noMicrophone: "No microphone"
        case .noAudio: "in time"
        case .network: "Couldn't reach"
        case .auth: "API key isn't working"
        case .modelAccess: "refused the transcription model"
        case .badRequest: "rejected the request"
        case .rateLimited: "Rate limited"
        case .quotaExhausted: "quota"
        case .timeout: "Timed out"
        case .localModel: "couldn't transcribe"
        case .validation: "Couldn't transcribe"
        case .safetyBlocked: "declined"
        case .storage: "Disk problem"
        }
    }

    private func matches(_ receipt: String) -> Bool {
        // ImageRenderer.cgImage (Apple, 2026-12-28) evaluates the real view.
        // Observe Text and the accessibility description independently.
        let label = draw().probeLabel
        guard (Observed.stop != nil) == (receipt == "locked") else { return false }
        switch (receipt, model.state) {
        case ("rest", .idleDot): return engineActive && idleEnabled && label.hasSuffix("ready")
        case ("rest", .hidden): return !engineActive || !idleEnabled
        case ("held", .listening(false)): return label == "Listening"
        case ("locked", .listening(true)): return label.contains("hands-free")
        case ("processing", .processing): return label == "Processing"
        case ("inserted", .success(2)): return label == "Inserted 2 words" && earcons.cues == [.success]
        case ("error", .error(let message)):
            guard case .failed(let reason) = state else { return false }
            return Observed.message == message && message.contains(Self.failureHint(reason))
                && label == "Error — \(message)" && earcons.cues == [.error]
        case (_, .notice(let message, false)):
            guard Observed.message == message, label == message else { return false }
            guard receipt == "copied" || earcons.cues.isEmpty else { return false }
            switch receipt {
            case "copied": return message.contains("⌘V") && earcons.cues == [.success]
            case "interrupted": return message.contains("interrupted") && message.contains("History")
            case "secure": return message.contains("Secure input") && message.contains("History")
            case "queued": return message.contains(queuedForSleep ? "slept" : "offline") && message.contains("History")
            case "silent":
                switch lastSilenceReason {
                case .disputed: return message.contains("speech") && message.contains("retry") && message.contains("History")
                case .tooNoisy: return message.contains("Too noisy")
                case .noSpeech: return message.contains("speech") && !message.contains("History")
                }
            default: return false
            }
        default: return false
        }
    }

    private static func permissions() {
        let cases: [(AccessibilityTrust.Grant, Bool, Bool, Bool, SetupGap?, Int)] = [
            /* permissions */
        ]
        precondition(cases.count == 24)
        var wrong = 0
        for (access, active, mic, key, expected, reads) in cases {
            var calls = 0
            func lookup() -> Bool { calls += 1; return key }
            let actual = SetupGap.first(accessibility: access, engineActive: active,
                                        microphoneAuthorized: mic, hasAPIKey: lookup())
            if actual != expected || calls != reads { wrong += 1 }
        }
        check("setup order and key reads", wrong, of: cases.count)
    }

    private static func retryReceipts() {
        let cases: [(RetryQueue.RetryOutcome, String?, TimeInterval, Bool)] = [
            /* retry cases */
        ]
        precondition(cases.count == 18)
        var wrong = 0
        for (outcome, hint, duration, success) in cases {
            let p = HUD()
            guard let notice = Self.retryNotice(for: outcome, provider: .openAI) else {
                if hint != nil { wrong += 1 }
                continue
            }
            p.showNotice(notice.message, for: notice.seconds, sound: notice.sound)
            let label = p.draw().probeLabel
            let dismiss = p.dismissTask
            dismiss?.fire()
            guard let hint, label.contains(hint), Observed.message == label,
                  p.earcons.cues == (success ? [.success] : []),
                  dismiss?.interval == .seconds(duration), p.model.state == .idleDot else {
                if wrong == 0 { print("First retry mismatch: \(outcome), \(label), \(p.earcons.cues)") }
                wrong += 1
                continue
            }
        }
        check("History retry notices and cues", wrong, of: cases.count)
    }

    static func receipts() {
        permissions()
        retryReceipts()
        let refusal = HUD()
        refusal.bindServiceResults()
        let current = ServiceRequest(provider: .gemini, configuration: "", credentialVersion: nil)
        refusal.queue.onServiceReply?(current, .auth)
        refusal.queue.onDrainBlocked?(current, .auth)
        check("the first queue refusal reaches the menu and names its service",
              refusal.keyProblem == .auth && refusal.draw().probeLabel.contains("Fixture") ? 0 : 1, of: 1)
        let switched = HUD()
        switched.keyProblem = .auth
        switched.bindServiceResults()
        let prior = ServiceRequest(provider: .openAI, configuration: "", credentialVersion: nil)
        switched.queue.onServiceReply?(prior, .words)
        check("an old retry cannot clear another account", switched.keyProblem == .auth ? 0 : 1, of: 1)
        check("a pending drain respects a newly discovered refusal",
              !refusal.queue.mayRetryAutomatically(.gemini) && refusal.lastMenuBarStatus?.icon == .attention ? 0 : 1, of: 1)
        refusal.queue.onServiceReply?(current, .words)
        check("successful explicit Retry releases the matching service",
              refusal.queue.mayRetryAutomatically(.gemini) && refusal.keyProblem == nil ? 0 : 1, of: 1)
        switched.queue.onServiceReply?(prior, .modelAccess)
        switched.queue.onDrainBlocked?(prior, .modelUnavailable)
        let message = switched.draw().probeLabel
        check("blocked notice uses the original service and settings page",
              message.contains("OpenAI") && message.contains("Transcription") && switched.keyProblem == .auth ? 0 : 1, of: 1)
        let stale = HUD()
        stale.bindServiceResults()
        stale.showNotice("Just recorded", for: 2, sound: nil)
        stale.queue.onDrainBlocked?(current, .auth)
        stale.services.replaceKey()
        stale.dismissTask?.fire()
        stale.queue.onServiceReply?(current, .auth)
        stale.queue.onDrainBlocked?(current, .auth)
        check("no delayed repair advice after replacing a key",
              stale.keyProblem == nil && stale.pillIsResting && stale.pendingNotice == nil ? 0 : 1, of: 1)
        var staleNotices = 0
        for foreground in [false, true] {
            let fixed = HUD()
            fixed.bindServiceResults()
            fixed.showNotice("Other feedback", for: 2, sound: nil)
            fixed.queue.onServiceReply?(current, .auth)
            fixed.queue.onDrainBlocked?(current, .auth)
            if foreground { fixed.onServiceReply?(current, .words) }
            else { fixed.queue.onServiceReply?(current, .words) }
            fixed.dismissTask?.fire()
            if !fixed.pillIsResting || fixed.keyProblem != nil { staleNotices += 1 }
        }
        check("a later success retires deferred advice for that service", staleNotices, of: 2)
        let oneTime = Self.retryNotice(for: .manualRetryRequired, provider: .openAI)?.message ?? ""
        check("one-time failure names its provider without an automatic promise",
              oneTime.contains("OpenAI") && oneTime.contains("Try again") && !oneTime.contains("automatic") ? 0 : 1, of: 1)
        let late = HUD()
        late.state = .failed(.auth)
        late.transition(to: late.state, provider: .openAI)
        let auth = late.draw().probeLabel
        let model = Self.copy(for: .modelAccess, provider: .openAI)
        check("the failing request owns the notice",
              auth.contains("OpenAI") && model.contains("OpenAI") && model.contains("Transcription") ? 0 : 1, of: 1)
        check("delayed HUD failure cannot change the current diagnosis", late.keyProblem == nil ? 0 : 1, of: 1)
        late.keyProblem = .modelAccess
        late.state = .done(.inserted)
        late.transition(to: late.state)
        check("delayed HUD success cannot change the current diagnosis", late.keyProblem == .modelAccess ? 0 : 1, of: 1)
        let interrupted = HUD()
        interrupted.insertedWordCount = nil
        interrupted.state = .done(.inserted)
        interrupted.transition(to: interrupted.state)
        check("no previous count after interruption",
              interrupted.model.state == .success(words: nil) && interrupted.draw().probeLabel == "Inserted" ? 0 : 1, of: 1)
        let disputed = HUD()
        disputed.state = .done(.silent)
        disputed.lastSilenceReason = .disputed
        disputed.transition(to: disputed.state)
        check("uncertain speech points to manual Retry", disputed.matches("silent") && disputed.panelVisible ? 0 : 1, of: 1)
        let cases: [(DictationState, DictationFailure?, String, DictationFailure?)] = [
            /* cases */
        ]
        precondition(cases.count == 84)
        var wrong = 0, count = 0
        for (stage, old, receipt, updated) in cases {
            for gap: SetupGap? in [nil, .accessibility, .accessibilitySomeApps, .microphone, .apiKey, .keyInactive] {
                for alternate in [false, true] {
                    let p = HUD()
                    p.state = stage
                    p.keyProblem = old
                    p.lastGap = gap
                    p.idleEnabled = !alternate
                    p.queuedForSleep = alternate
                    p.lastSilenceReason = alternate ? .tooNoisy : .noSpeech
                    var sent: [MenuBarStatus] = []
                    p.onMenuBarStatus = { sent.append($0) }
                    p.bindServiceResults()
                    if let reply = ServiceReply(stage) {
                        p.onServiceReply?(ServiceRequest(provider: .gemini, configuration: "", credentialVersion: nil), reply)
                    }
                    p.transition(to: stage, provider: .gemini)
                    // An unchanged refresh must leave the previous icon intact.
                    p.refreshStatus()
                    let listening = receipt == "held" || receipt == "locked"
                    let attention = (gap != nil && gap != .accessibilitySomeApps) || updated != nil
                    let icon: MenuBarStatus.Icon = listening ? .listening :
                        receipt == "processing" ? .processing : attention ? .attention : .idle
                    let menu = sent.first
                    let line: String
                    if listening { line = receipt == "held" ? "Listening" : "tap Fn to stop" }
                    else if receipt == "processing" { line = "Transcribing" }
                    else if let gap, gap != .accessibilitySomeApps || updated == nil { line = gap.message }
                    else if updated == .auth { line = "API key" }
                    else if updated == .modelAccess { line = "refused the transcription model" }
                    else { line = "hold Fn to dictate" }
                    let correct = p.matches(receipt) && p.keyProblem == updated && sent.count == 1
                        && menu?.canStop == listening && menu?.icon == icon && menu?.gap == gap
                        && menu?.line.contains(line) == true
                    if !correct {
                        if wrong == 0 { print("First receipt mismatch: \(stage), \(receipt), \(p.model.state), \(sent)") }
                        wrong += 1
                    }
                    count += 1
                }
            }
        }
        check("session receipts, key problems and menu", wrong, of: count)
    }
}
