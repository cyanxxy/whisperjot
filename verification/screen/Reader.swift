import Foundation

// Apple TaskLocal reference, reviewed 2026-12-26. No Accessibility
// framework is imported. A synthetic window lives for one async call.
struct Sample: Sendable {
    @TaskLocal static var active = Sample()
    var title = ""
    var text = ""
    var visible: NSRange?
    var cursor: Int?
    var knownSize = true
    var optedIn = false
}

typealias AXUIElement = Sample
let kAXFocusedWindowAttribute = 0, kAXTitleAttribute = 1, kAXFocusedUIElementAttribute = 2
let kAXVisibleCharacterRangeAttribute = 3, kAXSelectedTextRangeAttribute = 4
enum AXReadBack { static let wholeValueCap = 4_000 }
enum SecureInput { static let isActive = false }
func AXUIElementCreateApplication(_ pid: pid_t) -> Sample {
    precondition(pid == 7)
    return Sample.active
}
func AXUIElementSetMessagingTimeout(_ app: Sample, _ seconds: Float) {}
enum AXElement {
    static func elementAttribute(_ key: Int, of app: Sample, timeout: Float) -> Sample? { app }
    static func stringAttribute(_ key: Int, of app: Sample) -> String? {
        precondition(key == kAXTitleAttribute)
        return app.title
    }
    static func isReadableTextElement(_ item: Sample) -> Bool { true }
    static func characterCount(of item: Sample) -> Int? { item.knownSize ? item.text.utf16.count : nil }
    static func rangeAttribute(_ key: Int, of item: Sample) -> NSRange? {
        if key == kAXVisibleCharacterRangeAttribute { return item.visible }
        precondition(key == kAXSelectedTextRangeAttribute)
        return item.cursor.map { NSRange(location: $0, length: 0) }
    }
    static func string(in item: Sample, range: NSRange, wholeValueCap: Int) -> String? {
        precondition(range.location >= 0 && range.length > 0 && range.length <= 6_000)
        let text = item.text as NSString
        return NSMaxRange(range) <= text.length ? text.substring(with: range) : nil
    }
}

/* reader */

struct DictationContext { var targetPID: pid_t? }
struct SettingsStore { var useScreenContext: Bool { Sample.active.optedIn } }
struct DictionaryStore { func vocabulary() -> [String] { ["Known"] } }
enum SystemLexicon {
    static func isOrdinaryWord(_ word: String) -> Bool { word.hasPrefix("File") }
}
struct EditLearner {
    let isOrdinaryWord: (String) -> Bool
    func isOrdinary(_ term: String) -> Bool { isOrdinaryWord(term) }
}

enum ScreenVocabulary {
    // Hand the collector pre-ranked candidates. The XCTest target separately
    // exercises the original splitter, ranking, lexicon and casing logic.
    static func rankedCandidates(in text: String, excluding known: Set<String>) -> [String] {
        text.split(separator: " ").map(String.init).filter { !known.contains($0.lowercased()) }
    }
    static func isTechnicalIdentifier(_ word: String) -> Bool { word.hasSuffix("Kit") }
    /* collect */
}

@main
struct Check {
    static func read(_ sample: Sample) async -> String? {
        await Sample.$active.withValue(sample) { await ScreenTextReader().read(pid: 7) }
    }

    static func main() async {
        let field = String(repeating: "abcdefghijk", count: 1_000)
        var ranges = 0, collections = 0, oversize = 0
        for size in [1, 4_499, 4_500, 4_501, 5_999, 6_000, 6_001, 10_000] {
            let text = String(field.prefix(size))
            for cursor in Set([0, min(1, size), min(4_500, size), min(4_501, size), size]) {
                for known in [true, false] {
                    let actual = await read(Sample(text: text, cursor: cursor, knownSize: known))
                    let before = text.prefix(cursor).suffix(4_500)
                    let room = 6_000 - before.count
                    let tail = text.dropFirst(cursor)
                    let expected = String(before) + (known || tail.count >= room ? String(tail.prefix(room)) : "")
                    precondition(actual == (expected.isEmpty ? nil : expected), "cursor \(cursor) total \(size) known \(known)")
                    ranges += 1
                }
            }
            for start in [0, 7, 101] {
                let visible = NSRange(location: start, length: size)
                let actual = await read(Sample(text: field, visible: visible, cursor: 0))
                precondition(actual == String(field.dropFirst(start).prefix(size).suffix(6_000)))
                ranges += 1
            }
        }
        // Count actual title and field characters, excluding the join newline.
        for title in ["", "A", "Notebook", String(repeating: "T", count: 6_001)] {
            for length in [0, 5_992, 5_999, 6_000, 6_001] {
                let sample = Sample(title: title, text: field, visible: NSRange(location: 0, length: length))
                let text = await read(sample) ?? ""
                if text.filter({ $0 != "\n" }).count > 6_000 { oversize += 1 }
            }
        }
        for count in [0, 1, 15, 16, 17, 29, 30, 31, 32, 33, 63, 64, 65, 199, 200] {
            for stride in [1, 2, 5, 17, 201] {
                let names = (0..<count).map { $0 % stride == 0 ? "File\($0)Kit" : "File\($0)" }
                let text = (["Known"] + names).joined(separator: " ")
                for enabled in [false, true] {
                    for pid: pid_t? in [nil, 7] {
                        let sample = Sample(text: text, cursor: text.count, optedIn: enabled)
                        let actual = await Sample.$active.withValue(sample) {
                            await ScreenVocabulary.collectTerms(for: DictationContext(targetPID: pid))
                        }
                        let expected = enabled && pid != nil ? Array(names.filter { $0.hasSuffix("Kit") }.prefix(30)) : []
                        precondition(actual == expected)
                        collections += 1
                    }
                }
            }
        }
        print("Screen reader: \(ranges) range decisions, \(collections) collection cases")
        if oversize > 0 {
            print("FAIL combined screen text budget: \(oversize) of 20 title and field pairs exceed 6000 characters")
            exit(1)
        }
    }
}
