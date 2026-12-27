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

import AppKit
import CoreAudio
import JotCore

/// Owns the NSStatusItem. Plain NSStatusItem (not MenuBarExtra) so the icon can be
/// animated per state: listening = equalizer bars, processing = sequential pulse.
/// Template-only rendering (menu bar convention; macOS shows its own mic dot).
///
/// Main-actor by nature: it owns an NSStatusItem and mutates its button's image
/// and tooltip, all of which are main-actor-only AppKit state.
@MainActor
final class StatusItemController: NSObject {
    private let statusItem: NSStatusItem
    private let onOpenHistory: () -> Void
    private let onPasteLast: () -> Void
    private let onOpenSettings: () -> Void
    private let onToggleHandsFree: () -> Void
    private let onOpenAbout: () -> Void
    private let onFixSetup: () -> Void
    private var updatesItem: NSMenuItem?
    private var animationTimer: Timer?
    private var frameIndex = 0
    private var iconState: MenuBarStatus.Icon = .idle

    init(
        onOpenHistory: @escaping () -> Void,
        onPasteLast: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onToggleHandsFree: @escaping () -> Void,
        onOpenAbout: @escaping () -> Void,
        onFixSetup: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.onOpenHistory = onOpenHistory
        self.onPasteLast = onPasteLast
        self.onOpenSettings = onOpenSettings
        self.onToggleHandsFree = onToggleHandsFree
        self.onOpenAbout = onOpenAbout
        self.onFixSetup = onFixSetup
        super.init()

        statusItem.button?.image = Self.glyph(barHeights: Self.idleBars, dimmed: false)
        statusItem.button?.toolTip = AppIdentity.displayName
        statusItem.menu = makeMenu()
        statusItem.menu?.delegate = self
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.drawIcon() }
        }
    }

    private func setIcon(_ newState: MenuBarStatus.Icon) {
        guard newState != iconState else { return }
        iconState = newState
        drawIcon()
    }

    private func drawIcon() {
        animationTimer?.invalidate()
        animationTimer = nil
        frameIndex = 0

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        switch iconState {
        case .idle:
            statusItem.button?.image = Self.glyph(barHeights: Self.idleBars, dimmed: false)
        case .attention:
            statusItem.button?.image = Self.glyph(barHeights: Self.idleBars, dimmed: true)
        case .listening where reduceMotion, .processing where reduceMotion:
            statusItem.button?.image = Self.glyph(barHeights: Self.idleBars, dimmed: false, filled: true)
        case .listening, .processing:
            let interval = iconState == .listening ? 0.12 : 0.25
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                guard Thread.isMainThread else {
                    Task { @MainActor in self?.tickAnimation() }
                    return
                }
                MainActor.assumeIsolated { self?.tickAnimation() }
            }
            // .common mode keeps the glyph animating while the menu is open.
            RunLoop.main.add(timer, forMode: .common)
            animationTimer = timer
            tickAnimation()
        }
    }

    private func tickAnimation() {
        frameIndex += 1
        let heights: [CGFloat]
        switch iconState {
        case .listening:
            heights = Self.listeningFrames[frameIndex % Self.listeningFrames.count]
        case .processing:
            heights = Self.processingFrames[frameIndex % Self.processingFrames.count]
        default:
            heights = Self.idleBars
        }
        statusItem.button?.image = Self.glyph(barHeights: heights, dimmed: false)
    }

    // MARK: - Glyph drawing (original mark: pill outline + 3 waveform bars)

    private static let idleBars: [CGFloat] = [3.5, 6, 3.5]
    private static let listeningFrames: [[CGFloat]] = [
        [3, 6.5, 4], [5, 4, 6], [6.5, 5.5, 3.5], [4, 7, 5], [3.5, 5, 6.5],
    ]
    private static let processingFrames: [[CGFloat]] = [
        [6, 4, 4], [4, 6, 4], [4, 4, 6], [4, 6, 4],
    ]

    /// `filled` is the still "at work" mark for Reduce Motion: a solid pill with
    /// the bars cut out of it.
    private static func glyph(barHeights: [CGFloat], dimmed: Bool, filled: Bool = false) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let alpha: CGFloat = dimmed ? 0.4 : 1.0
            let pill = NSBezierPath(
                roundedRect: NSRect(x: 1, y: 3.5, width: 16, height: 11),
                xRadius: 5.5, yRadius: 5.5
            )
            pill.lineWidth = 1.5
            NSColor.black.withAlphaComponent(alpha).setStroke()
            pill.stroke()
            if filled {
                NSColor.black.setFill()
                pill.fill()
                NSGraphicsContext.current?.compositingOperation = .destinationOut
            }

            let barWidth: CGFloat = 1.8
            let xs: [CGFloat] = [5.1, 8.1, 11.1]
            for (x, height) in zip(xs, barHeights) {
                let bar = NSBezierPath(
                    roundedRect: NSRect(x: x, y: 9 - height / 2, width: barWidth, height: height),
                    xRadius: barWidth / 2, yRadius: barWidth / 2
                )
                NSColor.black.withAlphaComponent(alpha).setFill()
                bar.fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Menu

    private var statusLine: NSMenuItem?
    private var fixItem: NSMenuItem?
    private var repairItem: NSMenuItem?
    private var repair: AccessibilityTrust.Repair?
    private var handsFreeItem: NSMenuItem?

    /// The whole menu-bar picture in one call — icon, status line, the setup
    /// shortcut and the start/stop item always agree with each other.
    func apply(_ status: MenuBarStatus) {
        setIcon(status.icon)
        statusLine?.title = status.line
        if let gap = status.gap {
            fixItem?.title = gap.fixTitle
            fixItem?.isHidden = false
        } else {
            fixItem?.isHidden = true
        }
        repair = status.canStop ? nil : status.gap?.repair
        repairItem?.title = repair?.title ?? ""
        repairItem?.isHidden = repair == nil
        handsFreeItem?.title = status.canStop ? "Stop Dictation" : "Start Hands-Free Dictation"
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()

        let status = NSMenuItem(title: "Starting up…", action: nil, keyEquivalent: "")
        status.isEnabled = false
        statusLine = status
        menu.addItem(status)

        let fix = NSMenuItem(title: "", action: #selector(fixSetup), keyEquivalent: "")
        fix.target = self
        fix.isHidden = true
        fixItem = fix
        menu.addItem(fix)

        let reset = NSMenuItem(title: "", action: #selector(repairPermission), keyEquivalent: "")
        reset.target = self
        reset.isHidden = true
        repairItem = reset
        menu.addItem(reset)

        menu.addItem(.separator())

        let handsFree = NSMenuItem(title: "Start Hands-Free Dictation", action: #selector(toggleHandsFree), keyEquivalent: "")
        handsFree.target = self
        handsFreeItem = handsFree
        menu.addItem(handsFree)

        let pasteLast = NSMenuItem(title: "Paste Last Transcript", action: #selector(pasteLastTranscript), keyEquivalent: "")
        pasteLast.target = self
        menu.addItem(pasteLast)

        let history = NSMenuItem(title: "History…", action: #selector(openHistory), keyEquivalent: "")
        history.target = self
        menu.addItem(history)

        menu.addItem(.separator())

        // Which mic Jot hears through — moves the SYSTEM default input, exactly
        // like Control Center, so AirPods vs built-in is one click (dogfood).
        let micItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        let micMenu = NSMenu(title: "Microphone")
        micMenu.delegate = self
        micItem.submenu = micMenu
        menu.addItem(micItem)

        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())

        let about = NSMenuItem(title: "About \(AppIdentity.displayName)", action: #selector(openAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        // Only in a build that has an updater (`UpdateFeed`).
        if AppUpdater.shared != nil {
            let updates = NSMenuItem(title: Self.updatesTitle(waiting: false), action: #selector(checkForUpdates), keyEquivalent: "")
            updates.target = self
            menu.addItem(updates)
            updatesItem = updates
            NotificationCenter.default.addObserver(forName: .updateWaitingChanged, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.updatesItem?.title = Self.updatesTitle(waiting: AppUpdater.shared?.updateIsWaiting ?? false)
                }
            }
        }

        let quit = NSMenuItem(title: "Quit \(AppIdentity.displayName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        return menu
    }

    private static func updatesTitle(waiting: Bool) -> String {
        waiting ? "Update Available…" : "Check for Updates…"
    }

    @objc private func toggleHandsFree() { onToggleHandsFree() }
    @objc private func checkForUpdates() { AppUpdater.shared?.checkNow() }
    @objc private func openHistory() { onOpenHistory() }
    @objc private func openSettings() { onOpenSettings() }
    @objc private func repairPermission() {
        guard let repair else { return }
        Task { await repair.perform() }
    }

    @objc private func fixSetup() { onFixSetup() }
    @objc private func pasteLastTranscript() { onPasteLast() }
    @objc private func openAbout() { onOpenAbout() }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? AudioDeviceID else { return }
        AudioInputDevices.setDefault(id: id)
    }
}

extension StatusItemController: NSMenuDelegate {
    /// Rebuild the Microphone submenu each open — devices come and go
    /// (AirPods connect, headsets unplug) and the checkmark must be live.
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === statusItem.menu {
            // A denial can arrive after the initial menu status was rendered.
            repairItem?.isHidden = repair?.isAvailable != true
            return
        }
        guard menu.title == "Microphone" else { return }
        menu.removeAllItems()
        let current = AudioInputDevices.currentDefaultID()
        let devices = AudioInputDevices.list()
        if devices.isEmpty {
            let none = NSMenuItem(title: "No microphones found", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return
        }
        for device in devices {
            let item = NSMenuItem(title: device.name, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.id
            item.state = device.id == current ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let note = NSMenuItem(title: "Sets your Mac's input device", action: nil, keyEquivalent: "")
        note.isEnabled = false
        menu.addItem(note)
    }
}
