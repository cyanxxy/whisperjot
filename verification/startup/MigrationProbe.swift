// Test boundaries for IdentityMigration and FormattingSettingsMigration.
// The build script redirects domains and legacy root lookup here, and
// excludes the Keychain routine. No real preference domain is opened.
import Foundation
import JotCore

public final class ProbeDefaults {
    public static let standard = ProbeDefaults()
    static var legacy: [String: [String: Any]] = [:]
    var values: [String: Any] = [:]
    var snapshots: [[String: Any]] = []

    init() {}
    init?(suiteName: String) { values = Self.legacy[suiteName] ?? [:] }
    func persistentDomain(forName name: String) -> [String: Any]? { Self.legacy[name] }
    func removePersistentDomain(forName name: String) { Self.legacy.removeValue(forKey: name) }
    func object(forKey key: String) -> Any? { values[key] }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func array(forKey key: String) -> [Any]? { values[key] as? [Any] }
    func set(_ value: Any?, forKey key: String) {
        values[key] = value
        snapshots.append(values)
    }
    func removeObject(forKey key: String) { set(nil, forKey: key) }
}

final class ProbeFiles {
    static let shared = ProbeFiles()
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var refuseMove = false
    private let fm = FileManager.default

    func urls(for directory: FileManager.SearchPathDirectory, in domain: FileManager.SearchPathDomainMask) -> [URL] {
        precondition(directory == .applicationSupportDirectory && domain == .userDomainMask)
        return [base]
    }
    func fileExists(atPath path: String) -> Bool { fm.fileExists(atPath: path) }
    func createDirectory(at path: URL, withIntermediateDirectories parents: Bool) throws {
        try fm.createDirectory(at: path, withIntermediateDirectories: parents)
    }
    func moveItem(at source: URL, to destination: URL) throws {
        if refuseMove { throw CocoaError(.fileWriteUnknown) }
        try fm.moveItem(at: source, to: destination)
    }
}

@main
enum MigrationProbe {
    static let first = "com.ammaar.jot2"
    static let second = "com.google.transcribe"
    static var failures: [String] = []

    static func report(_ message: String) {
        FileHandle.standardOutput.write(Data((message + "\n").utf8))
    }

    static func main() throws {
        let base = ProbeFiles.shared.base
        FileLayout.overrideRoot = base.appendingPathComponent("current", isDirectory: true)
        try testFolders()
        testDomainOrder()
        testInterruptedFormatting()
        for failure in failures { report("FAIL " + failure) }
        if !failures.isEmpty { exit(1) }
    }

    static func testFolders() throws {
        let fm = FileManager.default
        let fs = ProbeFiles.shared
        for legacy in ["Jot2", "Google Transcribe"] {
            for installed in [false, true] {
                for refuse in [false, true] {
                    try fm.createDirectory(at: fs.base, withIntermediateDirectories: true)
                    let source = fs.base.appendingPathComponent(legacy).appendingPathComponent("recordings/old")
                    let current = FileLayout.recordingsRoot
                    try fm.createDirectory(at: source, withIntermediateDirectories: true)
                    let payload = Data([11, 12, 13])
                    try payload.write(to: FileLayout.audioCAF(in: source))
                    let existing = current.appendingPathComponent("existing")
                    if installed {
                        try fm.createDirectory(at: existing, withIntermediateDirectories: true)
                        try Data([99]).write(to: FileLayout.audioCAF(in: existing))
                    }
                    ProbeDefaults.standard.values = [:]
                    ProbeDefaults.legacy = [:]
                    fs.refuseMove = refuse
                    IdentityMigration.runIfNeeded()
                    fs.refuseMove = false
                    IdentityMigration.runIfNeeded()
                    let target = current.appendingPathComponent("old")
                    let moved = fm.fileExists(atPath: target.path)
                    let surviving = try Data(contentsOf: FileLayout.audioCAF(in: moved ? target : source))
                    precondition(surviving == payload, "Audio changed")
                    if installed {
                        let data = try Data(contentsOf: FileLayout.audioCAF(in: existing))
                        precondition(data == Data([99]), "Preexisting recording changed")
                    }
                    if !moved {
                        failures.append("migration_move \(legacy), installed=\(installed), refused=\(refuse), still in old folder on relaunch")
                    }
                    try fm.removeItem(at: fs.base)
                }
            }
        }
        report("Checked eight legacy folder histories and surviving audio bytes")
    }

    static func testDomainOrder() {
        let defaults = ProbeDefaults.standard
        for mask in 0..<8 {
            defaults.values = mask & 1 == 0 ? [:] : ["audioRetentionDays": 30]
            ProbeDefaults.legacy = [
                first: mask & 2 == 0 ? [:] : ["audioRetentionDays": 7],
                second: mask & 4 == 0 ? ["unknown": 1] : ["unknown": 1, "audioRetentionDays": 1],
            ]
            IdentityMigration.runIfNeeded()
            let expected: Int? = mask & 1 != 0 ? 30 : mask & 2 != 0 ? 7 : mask & 4 != 0 ? 1 : nil
            precondition(defaults.values["audioRetentionDays"] as? Int == expected)
            precondition(defaults.values["unknown"] == nil)
            precondition(ProbeDefaults.legacy[first] != nil && ProbeDefaults.legacy[second] == nil)
            defaults.set(0, forKey: "audioRetentionDays")
            let count = defaults.snapshots.count
            IdentityMigration.runIfNeeded()
            precondition(defaults.snapshots.count == count)
        }
        report("PASS eight preference precedence and relaunch cases")
    }

    static func testInterruptedFormatting() {
        var cases = 0
        for previous: Bool? in [nil, false, true] {
            for trips in [0, 1, 2, 3, 4] {
                let initial = ProbeDefaults()
                initial.values["smartFormatting"] = previous
                initial.values["gateTrips"] = Array(repeating: Date(timeIntervalSince1970: 0), count: trips)
                FormattingSettingsMigration.runIfNeeded(defaults: initial)
                for (offset, state) in initial.snapshots.enumerated() {
                    let restart = ProbeDefaults()
                    restart.values = state
                    FormattingSettingsMigration.runIfNeeded(defaults: restart)
                    cases += 1
                    if !(initial.values as NSDictionary).isEqual(to: restart.values) {
                        failures.append("migration_prefix old=\(String(describing: previous)), trips=\(trips), restart after write \(offset + 1)")
                    }
                }
            }
        }
        report("Checked \(cases) formatting migration write prefixes")
    }
}
