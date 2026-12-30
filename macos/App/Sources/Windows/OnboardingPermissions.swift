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

import Accessibility
import AppKit
import AVFoundation
import JotCore
import SwiftUI

// MARK: - Shared pieces

private func announce(_ message: String) {
    AccessibilityNotification.Announcement(message).post()
}

/// A tinted glyph, a title and a line of explanation: the top of every card.
private struct AccessHeader: View {
    let icon: String
    var tint: Color = JotUI.Colors.voice
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .center, spacing: JotUI.Spacing.s) {
            Image(systemName: icon)
                .font(.system(size: JotUI.SetupAccess.badgeGlyph, weight: .medium))
                .foregroundStyle(tint)
                .contentTransition(.opacity)
                .frame(width: JotUI.SetupAccess.badgeSize, height: JotUI.SetupAccess.badgeSize)
                .background(Circle().fill(tint.opacity(JotUI.Onboarding.currentRowWash)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
                Text(title)
                    .jotFont(.title)
                    .foregroundStyle(JotUI.Colors.onSurface)
                setupCaption(detail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One thing the access is used for.
private struct PurposeRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: JotUI.Spacing.s) {
            Image(systemName: icon)
                .font(.system(size: JotUI.SetupAccess.rowGlyph, weight: .medium))
                .foregroundStyle(JotUI.Colors.voice)
                .frame(width: JotUI.SetupAccess.rowGlyphWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: JotUI.Settings.lineGap) {
                Text(title)
                    .jotFont(.body)
                    .foregroundStyle(JotUI.Colors.onSurface)
                setupCaption(detail)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Numbered directions for the part that happens in System Settings.
private struct StepList: View {
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.s) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: JotUI.Spacing.s) {
                    Text("\(index + 1)")
                        .jotFont(.numeric)
                        .foregroundStyle(JotUI.Colors.onSurface)
                        .frame(width: JotUI.SetupAccess.stepSize, height: JotUI.SetupAccess.stepSize)
                        .background(Circle().fill(
                            JotUI.Colors.voice.opacity(JotUI.Onboarding.currentRowWash)
                        ))
                    Text(step)
                        .jotFont(.body)
                        .foregroundStyle(JotUI.Colors.onSurface)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Step \(index + 1): \(step)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The input level itself, not a decoration: segments light only for sound.
private struct InputLevelMeter: View {
    let level: Float
    let complete: Bool

    var body: some View {
        HStack(spacing: JotUI.SetupAccess.meterGap) {
            ForEach(0..<JotUI.SetupAccess.meterSegments, id: \.self) { index in
                Capsule().fill(color(at: index))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: JotUI.SetupAccess.meterHeight)
        .animation(JotMotion.fastEffects, value: level)
        .accessibilityHidden(true)
    }

    private func color(at index: Int) -> Color {
        if complete { return JotUI.Colors.success }
        let threshold = Float(index) / Float(JotUI.SetupAccess.meterSegments)
        return level > threshold
            ? JotUI.Colors.voice
            : JotUI.Colors.outlineVariant.opacity(JotUI.SetupAccess.meterIdleOpacity)
    }
}

/// Clearing a saved permission is never one stray click: the link only opens
/// a dialog that says what is removed and what happens next.
private struct ResetPermissionLink: View {
    let title: String
    let consequence: String
    let action: () -> Void
    @State private var confirming = false

    var body: some View {
        Button("Already switched on? Reset…") { confirming = true }
            .buttonStyle(.link)
            .jotFont(.labelSmall)
            .confirmationDialog(title, isPresented: $confirming, titleVisibility: .visible) {
                Button("Reset Permission", role: .destructive, action: action)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(consequence)
            }
    }
}

// MARK: - Microphone

struct MicScreen: View {
    let onNext: () -> Void
    let onMakeRoom: () -> Void
    @Environment(MicrophoneCheck.self) private var check
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var access = AVCaptureDevice.authorizationStatus(for: .audio)
    /// The macOS dialog, or a confirmed reset, is waiting on an answer.
    @State private var requesting = false
    @State private var openedSettings = false
    @State private var stillOff = false
    @State private var advancing = false
    /// Leaving stops the check; the result stays while the screen slides away.
    @State private var leftAfterHearing = false

    private var granted: Bool { access == .authorized }
    private var heard: Bool { check.phase == .heard || leftAfterHearing }

    var body: some View {
        ScreenScaffold(headline, explanation) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                switch access {
                case .authorized: testContent
                case .denied: deniedContent
                case .restricted: restrictedContent
                default: requestContent
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.defaultEffects, value: access)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.defaultEffects, value: check.phase)
        }
        .onAppear {
            advancing = false
            leftAfterHearing = false
        }
        .task(id: granted) {
            guard !granted else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: .jotDefaultInputChanged)) { _ in
            check.refreshInputs()
        }
        .onReceive(NotificationCenter.default.publisher(for: .jotInputDevicesChanged)) { _ in
            check.refreshInputs()
        }
        .onChange(of: check.phase) { _, phase in
            switch phase {
            case .heard: announce("Your microphone works.")
            case .quiet: announce(testStatus)
            case .failed(let explanation): announce(explanation)
            default: break
            }
        }
    }

    private var headline: String {
        if granted, case .failed = check.phase { return "Check your microphone." }
        return switch access {
        case .authorized: heard ? "Your mic works." : "Say hello."
        case .denied: "Your mic is switched off."
        case .restricted: "This Mac blocks the mic."
        default: "Let \(AppIdentity.displayName) hear you."
        }
    }

    private var explanation: String {
        if granted, case .failed = check.phase { return "Try another input or reconnect your microphone." }
        return switch access {
        case .authorized:
            heard ? "The level check is complete. Continue to set up typing." : "Speak normally. No key needed for this check."
        case .denied:
            "macOS won't show its question again, but you can turn the microphone on in System Settings."
        case .restricted:
            "The restriction can come from Screen Time or from whoever manages this Mac. \(AppIdentity.displayName) can't change it."
        default:
            "Continue to let macOS ask for microphone access, then try a quick sound check."
        }
    }

    // Apple HIG, Privacy › Pre-alert screens (2026-12-30): one button that
    // opens the system alert, not titled "Allow", and no way around it here.
    @ViewBuilder
    private var requestContent: some View {
        SetupCard {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                PurposeRow(icon: "mic.fill", title: "Dictate on demand",
                           detail: "Hold your shortcut to record, then release it to type.")
                PurposeRow(icon: "waveform", title: "A quick check comes next",
                           detail: "It measures sound level only. Nothing you say in it is saved or sent.")
                PurposeRow(icon: "arrow.up.right", title: "You control where speech goes",
                           detail: "Use a model on this Mac or send dictations to your selected service.")
            }
        }
        PrimaryButton(title: requesting ? "Waiting for macOS…" : "Continue", disabled: requesting, action: request)
    }

    @ViewBuilder
    private var deniedContent: some View {
        SetupCard {
            StepList(steps: [
                "Open Privacy & Security → Microphone.",
                "Turn on \(AppIdentity.displayName). If prompted, quit and reopen the app.",
                "Return here to test your microphone.",
            ])
        }
        if stillOff {
            setupCaption("Still off. macOS reports no microphone access for \(AppIdentity.displayName).")
        }
        HStack(spacing: JotUI.Spacing.m) {
            PrimaryButton(title: "Open Microphone Settings", disabled: requesting) {
                openedSettings = true
                onMakeRoom()
                AccessibilityTrust.openMicrophoneSettings()
            }
            SecondaryButton(title: "Check Again", style: .body, action: checkAgain)
        }
        HStack(spacing: JotUI.Spacing.m) {
            SecondaryButton(title: "Continue Without Microphone", action: advance)
            if openedSettings || stillOff {
                ResetPermissionLink(
                    title: "Reset microphone permission?",
                    consequence: "This clears the microphone choice macOS saved for \(AppIdentity.displayName), then macOS asks you again. Other apps aren't affected.",
                    action: reset
                )
                .disabled(requesting)
            }
        }
    }

    @ViewBuilder
    private var restrictedContent: some View {
        SetupCard {
            AccessHeader(
                icon: "lock.fill", tint: JotUI.Colors.onSurfaceVariant,
                title: "Microphone restricted",
                detail: stillOff
                    ? "Still restricted. You can finish setup and come back to this later."
                    : "Ask whoever manages this Mac, or check Screen Time. Dictation needs a microphone, but you can finish the rest of setup."
            )
        }
        HStack(spacing: JotUI.Spacing.m) {
            PrimaryButton(title: "Continue Without Microphone", action: advance)
            SecondaryButton(title: "Check Again", style: .body, action: checkAgain)
        }
    }

    @ViewBuilder
    private var testContent: some View {
        SetupCard {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                AccessHeader(
                    icon: testIcon, tint: testTint,
                    title: check.inputName ?? "Microphone",
                    detail: testStatus
                )
                InputLevelMeter(level: canRestart ? 0 : check.level, complete: heard)
                if check.inputs.count > 1 || (check.selectedInput == nil && !check.inputs.isEmpty) {
                    Divider()
                    inputPicker
                }
            }
        }
        .onAppear { check.start() }
        .onDisappear { check.stop() }
        setupCaption("This check measures sound level only. Nothing is saved or sent.")
        testActions
    }

    private var inputPicker: some View {
        HStack(spacing: JotUI.Spacing.s) {
            setupCaption("Changing this changes the input for your whole Mac.")
                .frame(maxWidth: .infinity, alignment: .leading)
            Picker("Microphone", selection: Binding(
                get: { check.selectedInput },
                set: { if let id = $0 { check.choose(id) } }
            )) {
                if check.selectedInput == nil {
                    Text("Choose a microphone").tag(nil as AudioDeviceID?)
                }
                ForEach(check.inputs) { device in Text(device.name).tag(Optional(device.id)) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: JotUI.SetupAccess.pickerWidth)
        }
    }

    // Hearing speech never moves the screen on: the user does, with Continue.
    private var testActions: some View {
        HStack(spacing: JotUI.Spacing.m) {
            if heard {
                PrimaryButton(title: "Continue", isDefault: true, action: advance)
                SecondaryButton(title: "Test Again", style: .body) { check.start() }
            } else if canRestart {
                PrimaryButton(title: "Try Again") { check.start() }
                SecondaryButton(title: "Continue Without Testing", style: .body, action: advance)
            } else {
                let receiving = check.phase == .receiving
                if receiving {
                    PrimaryButton(title: "Continue", isDefault: true, action: advance)
                } else {
                    SecondaryButton(title: "Skip Test", style: .body, action: advance)
                }
            }
        }
    }

    private var canRestart: Bool {
        switch check.phase {
        case .failed: true
        case .idle: !advancing
        default: false
        }
    }

    private var testIcon: String {
        if heard { return "checkmark" }
        if case .failed = check.phase { return "exclamationmark.triangle.fill" }
        return "mic.fill"
    }

    private var testTint: Color {
        if heard { return JotUI.Colors.success }
        if case .failed = check.phase { return JotUI.Colors.error }
        return JotUI.Colors.voice
    }

    private var testStatus: String {
        if heard { return "Heard you." }
        switch check.phase {
        case .idle: return "The microphone check is off."
        case .starting: return "Connecting…"
        case .listening: return "Listening. Say a few words."
        case .quiet: return "Very quiet so far. Speak up, move closer, or choose another microphone."
        case .receiving: return "Picking up sound. Keep talking, or continue."
        case .heard: return "Heard you."
        case .failed(let explanation): return explanation
        }
    }

    private func request() {
        guard !requesting else { return }
        requesting = true
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            requesting = false
            refresh()
        }
    }

    private func reset() {
        guard !requesting else { return }
        requesting = true
        stillOff = false
        onMakeRoom()
        Task {
            await AccessibilityTrust.Repair.microphone.perform()
            requesting = false
            refresh()
        }
    }

    private func checkAgain() {
        refresh()
        stillOff = !granted
        if stillOff { announce(access == .restricted ? "Microphone access is restricted." : "The microphone is still off.") }
    }

    private func refresh() {
        let now = AVCaptureDevice.authorizationStatus(for: .audio)
        guard now != access else { return }
        let wasGranted = granted
        access = now
        stillOff = false
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "microphone")
        if now == .authorized {
            announce("Microphone access is on.")
        } else if wasGranted {
            check.stop()
        }
    }

    private func advance() {
        guard !advancing else { return }
        leftAfterHearing = heard
        advancing = true
        check.stop()
        onNext()
    }
}

// MARK: - Typing

struct AccessibilityScreen: View {
    let onNext: () -> Void
    let onMakeRoom: () -> Void
    let dictationKeyLive: () -> Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var grant = AccessibilityTrust.grant
    @State private var needsKey = false
    @State private var canPost = false
    @State private var requested = false
    @State private var slowGrant = false
    @State private var stillOff = false
    @State private var resetting = false
    @State private var advancing = false

    private var granted: Bool { grant != .none }

    var body: some View {
        ScreenScaffold(headline, explanation) {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                if granted {
                    grantedContent
                } else if requested {
                    directionsContent
                } else {
                    requestContent
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.defaultEffects, value: grant)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.defaultEffects, value: requested)
            .animation(reduceMotion ? JotMotion.reducedMotion : JotMotion.defaultEffects, value: slowGrant || stillOff)
        }
        .onAppear {
            advancing = false
            if granted, !dictationKeyLive() { retryShortcut() }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                refresh()
                let mayStart = granted && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                let previouslyAllowed = canPost
                canPost = mayStart && AccessibilityTrust.canPostEvents
                if needsKey, !previouslyAllowed, canPost { retryShortcut() }
                needsKey = mayStart && !dictationKeyLive()
            }
        }
        // Counted from the request, not from the screen appearing.
        .task(id: requested) {
            guard requested, !slowGrant else { return }
            try? await Task.sleep(for: JotMotion.Setup.repairDelay)
            if !Task.isCancelled { slowGrant = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private var headline: String {
        if granted { return needsKey ? "Check your shortcut." : "Typing access is on." }
        return requested ? "Switch it on in Settings." : "Let it type for you."
    }

    private var explanation: String {
        switch grant {
        case .allApps:
            "macOS allows \(AppIdentity.displayName) to type in your apps."
        case .someApps:
            "macOS allows \(AppIdentity.displayName) to type in the apps you selected."
        case .none:
            requested
                ? "Follow these steps in Privacy & Security. We’ll check for changes automatically."
                : "To type in other apps, \(AppIdentity.displayName) needs access in \(AccessibilityTrust.paneName)."
        }
    }

    // The uses are the ones docs/PRIVACY.md lists; keep the two in step.
    @ViewBuilder
    private var requestContent: some View {
        SetupCard {
            VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
                PurposeRow(icon: "keyboard", title: "Recognize your shortcut",
                           detail: "Start and stop dictation without switching apps.")
                PurposeRow(icon: "character.cursor.ibeam", title: "Type at your cursor",
                           detail: "Your words go straight into the app in front.")
                PurposeRow(icon: "text.magnifyingglass", title: "Learn from your corrections",
                           detail: "Re-reads the words it typed and a few characters around them. You can turn this off in Settings.")
            }
        }
        setupCaption(AccessibilityTrust.guide.choosesApps
            ? "Choose only the apps where you want to dictate. You can edit that list later."
            : "This macOS permission allows broad control of your Mac. You can turn it off in Privacy & Security.")
        // The same HIG rule as the mic screen where macOS shows a dialog.
        // Where it shows none, the button says what it opens instead.
        HStack(spacing: JotUI.Spacing.m) {
            PrimaryButton(title: AccessibilityTrust.promptAppears ? "Continue" : "Open System Settings", action: request)
            if !AccessibilityTrust.promptAppears { laterButton }
        }
    }

    @ViewBuilder
    private var directionsContent: some View {
        SetupCard {
            StepList(steps: AccessibilityTrust.guide.steps(appName: AppIdentity.displayName))
        }
        if stillOff {
            setupCaption("Still off. macOS reports no typing access for this copy of \(AppIdentity.displayName).")
        } else if AccessibilityTrust.guide.choosesApps {
            setupCaption("For each app you can pick Ask First or At Any Time. At Any Time lets \(AppIdentity.displayName) type there without macOS asking.")
        }
        HStack(spacing: JotUI.Spacing.m) {
            PrimaryButton(title: "Open System Settings", disabled: resetting, action: openSettings)
            SecondaryButton(title: "Check Again", style: .body, action: checkAgain)
            laterButton
        }
        if slowGrant || stillOff {
            ResetPermissionLink(
                title: "Reset typing permission?",
                consequence: "The switch may belong to an earlier copy of \(AppIdentity.displayName). This removes the saved permission, including any apps you chose for it, so you can turn it on again. Other apps aren't affected.",
                action: reset
            )
            .disabled(resetting)
        }
    }

    @ViewBuilder
    private var grantedContent: some View {
        SetupCard {
            AccessHeader(
                icon: "checkmark", tint: JotUI.Colors.success,
                title: grant == .someApps ? "On for the apps you chose" : "On for all apps",
                detail: grantedDetail
            )
        }
        if needsKey {
            setupCaption("Typing is allowed, but the shortcut hasn’t started. Check access, then quit and reopen the app if needed.", isError: true)
            HStack(spacing: JotUI.Spacing.s) {
                if canPost {
                    PrimaryButton(title: "Try Again", action: retryShortcut)
                    SecondaryButton(title: "Open Settings", style: .body, action: openSettings)
                } else {
                    PrimaryButton(title: "Request Shortcut Access") {
                        onMakeRoom()
                        AccessibilityTrust.requestEventAccess()
                    }
                }
                laterButton
            }
        } else {
            HStack(spacing: JotUI.Spacing.m) {
                PrimaryButton(title: "Continue", isDefault: true, action: advance)
                SecondaryButton(title: grant == .someApps ? "Change Apps…" : "Open System Settings",
                                style: .body, action: openSettings)
            }
        }
    }

    private func retryShortcut() {
        needsKey = false
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "accessibility")
    }

    private var grantedDetail: String {
        if grant == .someApps {
            return "Dictation is limited to that list. To change it, open \(AccessibilityTrust.paneName) in Privacy & Security and click the info button next to \(AppIdentity.displayName)."
        }
        return AccessibilityTrust.guide.choosesApps
            ? "To limit it to certain apps, remove \(AppIdentity.displayName) from \(AccessibilityTrust.paneName), then add it again and click Choose Apps."
            : "You can switch it off any time in Privacy & Security, under \(AccessibilityTrust.paneName)."
    }

    private var laterButton: some View {
        SecondaryButton(title: "Set Up Later", style: .body, action: advance)
            .help("The dictation key stays off until this is on. You can turn it on any time from the menu bar.")
    }

    private func request() {
        onMakeRoom()
        requested = true
        Task { await AccessibilityTrust.request() }
    }

    private func openSettings() {
        onMakeRoom()
        AccessibilityTrust.openSettings()
    }

    private func reset() {
        guard !resetting else { return }
        resetting = true
        stillOff = false
        onMakeRoom()
        Task {
            await AccessibilityTrust.Repair.typing.perform()
            resetting = false
            refresh()
        }
    }

    private func checkAgain() {
        refresh()
        stillOff = !granted
        if stillOff { announce("Typing access is still off.") }
    }

    private func refresh() {
        let now = AccessibilityTrust.grant
        guard now != grant else { return }
        grant = now
        stillOff = false
        // Any grant lets the key start; the controller decides.
        NotificationCenter.default.post(name: .gtSettingDidChange, object: "accessibility")
        guard now != .none else {
            announce("Typing access is off.")
            return
        }
        announce(headline)
    }

    private func advance() {
        guard !advancing else { return }
        advancing = true
        onNext()
    }
}
