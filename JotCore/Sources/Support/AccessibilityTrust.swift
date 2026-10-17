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
import ApplicationServices
import Foundation

/// Accessibility trust, and the one repair of it macOS leaves to the app.
///
/// TCC stores the grant against the app's code requirement, and an ad-hoc
/// build's requirement is its cdhash. After a rebuild the list in System
/// Settings still shows the app switched ON — but the record belongs to the
/// previous binary, tccd logs "Failed to match existing code requirement",
/// and `AXIsProcessTrusted()` stays false. Toggling that row, or relaunching,
/// changes nothing: the row is not this app.
///
/// So a request first clears this app's own record. When the app is not
/// trusted, whatever record exists is missing, off, or stale like that — none
/// of them worth keeping. The prompt then files a fresh record for THIS
/// binary, and switching it on takes effect immediately.
public enum AccessibilityTrust {
    public static var isTrusted: Bool { AXIsProcessTrusted() }

    /// The Accessibility list in System Settings › Privacy & Security.
    public static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    /// Clears a stale record if needed, shows the system prompt, and opens the
    /// list. A no-op once trusted.
    @MainActor
    public static func request() async {
        guard !isTrusted else { return }
        // Never without an id: a bare `tccutil reset Accessibility` clears the
        // grant of every app on the Mac.
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            await resetRecord(for: bundleID)
        }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        NSWorkspace.shared.open(settingsURL)
    }

    /// `tccutil reset Accessibility <bundle id>` — scoped to this app only, and
    /// needs no administrator rights for the user's own apps.
    static func resetArguments(bundleID: String) -> [String] {
        ["reset", "Accessibility", bundleID]
    }

    /// Off the main actor (tccutil is a process launch), and awaited: the
    /// prompt must not run until the stale record is gone, or it re-reads it.
    private static func resetRecord(for bundleID: String) async {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = resetArguments(bundleID: bundleID)
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                Log.permissions.info("AccessibilityTrust: cleared own record (tccutil exit \(process.terminationStatus))")
            } catch {
                // Not fatal: the prompt and the list still work for a fresh install.
                Log.permissions.error("AccessibilityTrust: tccutil failed: \(error.localizedDescription, privacy: .public)")
            }
        }.value
    }
}
