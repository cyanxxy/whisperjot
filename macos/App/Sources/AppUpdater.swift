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

import AppKit
import JotCore
import Sparkle

extension Notification.Name {
    /// An update found by a scheduled check started or stopped waiting for
    /// the user to look at it.
    static let updateWaitingChanged = Notification.Name("updateWaitingChanged")
}

/// Sparkle, for a build that was given somewhere to look (`UpdateFeed`).
///
/// What Sparkle does is its own: fetch the feed, check the EdDSA signature
/// against `SUPublicEDKey`, show the update, install it. This type holds the
/// three decisions that are this app's (sparkle-project.org/documentation
/// and the 2.10.1 headers, read 2026-11-20):
///
/// - No feed, no updater. `shared` is nil in a build from source, and
///   everything that offers updates hides itself.
/// - Checking on a schedule is the user's switch, off until they turn it on
///   (`SUEnableAutomaticChecks` is false in Info.plist, which also keeps
///   Sparkle from asking on the second launch). Sparkle stores the switch in
///   this app's defaults itself, so there is no copy of it in `SettingsStore`
///   to drift. "Check for Updates…" works either way.
/// - A menu-bar app has no Dock icon to bounce, so an update found by a
///   scheduled check opens behind whatever the user is working in. That is
///   Sparkle's "gentle reminder" case: the menu says an update is waiting
///   until the user has seen it.
@MainActor
final class AppUpdater: NSObject, @preconcurrency SPUStandardUserDriverDelegate {
    static let shared: AppUpdater? = UpdateFeed.current.map { _ in AppUpdater() }

    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: self
    )

    private(set) var updateIsWaiting = false {
        didSet {
            guard updateIsWaiting != oldValue else { return }
            NotificationCenter.default.post(name: .updateWaitingChanged, object: nil)
        }
    }

    func start() {
        controller.startUpdater()
        Log.ui.info("updater started; scheduled checks \(self.checksOnSchedule ? "on" : "off", privacy: .public)")
    }

    var checksOnSchedule: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var canCheck: Bool { controller.updater.canCheckForUpdates }

    var lastCheck: Date? { controller.updater.lastUpdateCheckDate }

    /// Also how an update that is waiting is brought to the front.
    func checkNow() {
        NSApp.activate(ignoringOtherApps: true)
        controller.updater.checkForUpdates()
    }

    // MARK: SPUStandardUserDriverDelegate

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        if !state.userInitiated {
            updateIsWaiting = true
        }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        updateIsWaiting = false
    }

    func standardUserDriverWillFinishUpdateSession() {
        updateIsWaiting = false
    }
}
