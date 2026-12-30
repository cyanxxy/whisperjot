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
    var optedIn = true
    var secure = false
    var readable = true
    var oversizedReply = false
    var fieldBudget: Int {
        let units = title.utf16.count
        return (1...6_000).contains(units) ? max(0, 5_999 - units) : 6_000
    }
}

typealias AXUIElement = Sample
let kAXFocusedWindowAttribute = 0, kAXTitleAttribute = 1, kAXFocusedUIElementAttribute = 2
let kAXVisibleCharacterRangeAttribute = 3, kAXSelectedTextRangeAttribute = 4
enum AXReadBack { static let wholeValueCap = 4_000 }
enum SecureInput { static var isActive: Bool { Sample.active.secure } }
func AXUIElementCreateApplication(_ pid: pid_t) -> Sample {
    precondition(pid == 7 && Sample.active.optedIn && !Sample.active.secure)
    return Sample.active
}
func AXUIElementSetMessagingTimeout(_ app: Sample, _ seconds: Float) {}
enum AXElement {
    static func elementAttribute(_ key: Int, of app: Sample, timeout: Float) -> Sample? {
        precondition(key != kAXFocusedUIElementAttribute || app.fieldBudget > 0)
        return app
    }
    static func stringAttribute(_ key: Int, of app: Sample) -> String? {
        precondition(key == kAXTitleAttribute)
        return app.title
    }
    static func isReadableTextElement(_ item: Sample) -> Bool { item.readable }
    static func characterCount(of item: Sample) -> Int? { item.knownSize ? item.text.utf16.count : nil }
    static func rangeAttribute(_ key: Int, of item: Sample) -> NSRange? {
        precondition(item.readable)
        if key == kAXVisibleCharacterRangeAttribute { return item.visible }
        precondition(key == kAXSelectedTextRangeAttribute)
        return item.cursor.map { NSRange(location: $0, length: 0) }
    }
    static func string(in item: Sample, range: NSRange, wholeValueCap: Int) -> String? {
        precondition(range.location >= 0 && range.length > 0 && range.length <= item.fieldBudget)
        precondition(item.readable && wholeValueCap <= item.fieldBudget)
        if item.oversizedReply { return item.text }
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
        var ranges = 0, collections = 0, budgets = 0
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
        let emoji = String(repeating: "😀", count: 2_999)
        for title in ["", "A", "Notebook", emoji, emoji + "A", emoji + "😀", String(repeating: "T", count: 6_001)] {
            let kept = title.utf16.count > 6_000 ? "" : title
            for length in [0, 5_992, 5_999, 6_000, 6_001] {
                let sample = Sample(title: title, text: field, visible: NSRange(location: 0, length: length))
                let text = await read(sample) ?? ""
                let tail = String(field.prefix(length).suffix(sample.fieldBudget))
                let expected = [kept, tail].filter { !$0.isEmpty }.joined(separator: "\n")
                precondition(text == expected && text.utf16.count <= 6_000)
                budgets += 1
            }
        }
        let title = String(repeating: "e\u{301}", count: 2_997) + "A"
        for known in [true, false] {
            let text = await read(Sample(title: title, text: "abc😀X", cursor: 6, knownSize: known))
            precondition(text == title + "\n😀X")
        }
        let secure = await read(Sample(title: "Private", text: field, cursor: 7, secure: true))
        let password = await read(Sample(title: "Safe", text: field, cursor: 7, readable: false))
        let excessive = await read(Sample(title: title, text: field, cursor: 7, oversizedReply: true))
        precondition(secure == nil && password == "Safe" && excessive == title)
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
        print("Screen reader: \(ranges) range decisions, \(budgets) combined budgets, \(collections) collection cases")
    }
}
