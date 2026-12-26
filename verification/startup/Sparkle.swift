// Test double for the app-facing subset of Sparkle 2.10.1. Checked the
// SPUStandardUpdaterController and SPUStandardUserDriverDelegate headers
// on 2026-12-26. No feed, networking, signatures or installation are simulated.
import Foundation

public struct SUAppcastItem: Sendable { public init() {} }
public struct SPUUserUpdateState: Sendable {
    public let userInitiated: Bool
    public init(userInitiated: Bool) { self.userInitiated = userInitiated }
}

public protocol SPUStandardUserDriverDelegate: AnyObject {
    var supportsGentleScheduledUpdateReminders: Bool { get }
    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    )
    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem)
    func standardUserDriverWillFinishUpdateSession()
}

@MainActor
public final class SPUStandardUpdaterController {
    public static private(set) var instances = 0
    public static private(set) var starts = 0
    public static private(set) var manualChecks = 0
    public static var savedChoice: Bool?
    public var updater: SPUStandardUpdaterController { self }
    public var canCheckForUpdates: Bool { Self.starts > 0 }
    public var automaticallyChecksForUpdates: Bool {
        get { Self.savedChoice ?? (Bundle.main.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool ?? true) }
        set { Self.savedChoice = newValue }
    }

    public init(startingUpdater: Bool, updaterDelegate: Any?, userDriverDelegate: SPUStandardUserDriverDelegate) {
        Self.instances += 1
        if startingUpdater { startUpdater() }
    }

    public func startUpdater() { Self.starts += 1 }
    public func checkForUpdates() { Self.manualChecks += 1 }
}
