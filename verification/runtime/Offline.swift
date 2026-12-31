import Foundation

// FluidAudio 0.18.5, 2026-12-31. This executable has neither FluidAudio
// nor Core ML. A recovery-capable loader records its fetch instead of
// deleting a cache or making a request. Run only one scenario at a time.
enum Cache: CaseIterable {
    case missing, partial, missingProgram, missingWeight, corrupt, good, noTokenizer, badTokenizer, unexpectedHead, cancelled
    var complete: Bool { ![.missing, .partial, .missingProgram, .missingWeight].contains(self) }
}
enum Asset: String, CaseIterable {
    case v3, ultra, ctc110m, vad
    var version: Self { self }
    var modelID: String { rawValue }
    var displayName: String { rawValue }
    var folder: URL { URL(fileURLWithPath: rawValue, isDirectory: true) }
}
typealias ParakeetVariant = Asset
enum ModelNames {
    enum ASR { static let ctcHeadFile = "CtcHead.mlmodelc" }
}
@MainActor
struct FileManager {
    static let `default` = FileManager()
    func fileExists(atPath path: String) -> Bool {
        precondition(path.hasSuffix("/" + ModelNames.ASR.ctcHeadFile))
        return Spy.cache == .unexpectedHead
    }
}
enum TranscriptionError: Error {
    case modelUnavailable(model: String, detail: String?)
    case localModel(String)
}
enum Refused: Error { case bundle, tokenizer }

@MainActor
enum Spy {
    static var cache = Cache.good
    static var events: [String] = []
    static func check(_ folder: URL, _ asset: Asset) -> Bool {
        precondition(folder == asset.folder)
        events.append("check \(asset.rawValue)")
        return cache.complete
    }
    static func open(_ folder: URL, _ asset: Asset, repair: Bool = false) throws {
        precondition(folder == asset.folder)
        if cache == .unexpectedHead {
            events.append("unchecked head")
            throw Refused.bundle
        }
        if cache == .cancelled && asset != .ctc110m { throw CancellationError() }
        if !cache.complete || cache == .corrupt {
            events.append(repair ? "fetch \(asset.rawValue)" : cache.complete ? "refused" : "unsafe load")
            throw Refused.bundle
        }
        events.append("opened \(asset.rawValue)")
    }
}

@MainActor
struct AsrModels {
    static func modelsExist(at directory: URL, version: Asset) -> Bool { Spy.check(directory, version) }
    static func loadLocal(from directory: URL, version: Asset) throws -> Self {
        try Spy.open(directory, version)
        return Self()
    }
    static func load(from directory: URL, version: Asset) throws -> Self {
        try Spy.open(directory, version, repair: true)
        return Self()
    }
    static func download(version: Asset, progressHandler: (Progress) -> Void) async throws {
        Spy.events.append("download \(version.rawValue)")
    }
}

@MainActor
struct CtcModels {
    static func modelsExist(at directory: URL) -> Bool { Spy.check(directory, .ctc110m) }
    static func loadDirect(from directory: URL, variant: Asset) async throws -> Self {
        try Spy.open(directory, variant)
        return Self()
    }
    static func load(from directory: URL, variant: Asset) async throws -> Self {
        try Spy.open(directory, variant, repair: true)
        return Self()
    }
    static func download(variant: Asset, progressHandler: (Progress) -> Void) async throws -> URL {
        Spy.events.append("download \(variant.rawValue)")
        return variant.folder
    }
}

@MainActor
enum ParakeetModel {
    static func directory(_ variant: Asset) -> URL { variant.folder }
    /* asr-loader */
    static func prepare(_ variant: Asset) async throws {
        /* asr-call */
        _ = models
    }
}

@MainActor
final class ParakeetVocabulary {
    static let variant = Asset.ctc110m
    static var directory: URL { variant.folder }
    static var shared: ParakeetVocabulary { ParakeetVocabulary() }
    /* ctc-loader */
    func ctcModelsIfInstalled() async throws -> CtcModels? {
        // The earlier presence check succeeded. Files can change before load.
        /* ctc-call */
        return loaded
    }
    static func shouldBoost(keywords: [String]) -> Bool { true }
    static func usableTerms(from terms: [String]) -> [String] { terms }
    static func configureBoosting(on manager: Int, terms: [String], ctcModels: CtcModels) async throws {
        if Spy.cache == .cancelled { throw CancellationError() }
        if Spy.cache == .noTokenizer || Spy.cache == .badTokenizer { throw Refused.tokenizer }
        Spy.events.append("boosted")
    }
    static func live() async throws {
        let manager = 1, biasTerms = ["Example"]
        /* live */
        Spy.events.append("live")
    }
}

struct MLModel {
    @MainActor static func load(contentsOf url: URL, configuration: Int) async throws -> Self {
        try Spy.open(url, .vad)
        return Self()
    }
}
struct VadManager {
    let config: Int
    let vadModel: MLModel
}
@MainActor
enum SileroSpeechDetector {
    // The XCTest fixture checks real files. This probe checks the guard
    // between scheduling a load and asking Core ML to open the bundle.
    static func isInstalled(at directory: URL) -> Bool { Spy.check(directory, .vad) }
    static func load() async throws -> VadManager? {
        let modelDirectory = Asset.vad.folder
        /* vad-gate */
        let url = modelDirectory, config = 0, mlConfig = 0
        /* vad */
        return manager
    }
}
@MainActor
enum ModelHub {
    static func download(_ item: Asset, to folder: URL, progressHandler: Int?) async throws {
        Spy.events.append("download \(item.rawValue)")
    }
}

@main @MainActor
struct Check {
    static func autoLoad(_ variant: Asset) async throws {
        switch variant {
        case .v3, .ultra: try await ParakeetModel.prepare(variant)
        case .ctc110m: try await ParakeetVocabulary.live()
        case .vad: _ = try await SileroSpeechDetector.load()
        }
    }
    static func install(_ variant: Asset) async throws {
        func progress(_ amount: Double) {}
        switch variant {
        case .v3, .ultra: /* asr-install */
        case .ctc110m: /* ctc-install */
        case .vad:
            let modelsRoot = variant.folder, handler: Int? = nil
            /* vad-install */
        }
    }
    static func expected(_ asset: Asset, _ cache: Cache) -> [String] {
        let id = asset.rawValue
        if cache == .unexpectedHead { return ["model \(id)"] }
        if cache == .cancelled {
            return asset == .ctc110m ? ["check \(id)", "opened \(id)", "cancelled"] : ["check \(id)", "cancelled"]
        }
        var result = ["check \(id)"]
        if cache.complete { result.append(cache == .corrupt ? "refused" : "opened \(id)") }
        if asset == .ctc110m {
            if cache == .good { result.append("boosted") }
            result.append("live")
        } else if cache == .corrupt || (!cache.complete && asset != .vad) {
            result.append(asset == .vad ? "undecided" : "model \(id)")
        }
        return result
    }
    static func main() async throws {
        var failures = 0, cases = 0
        for variant in Asset.allCases {
            for cache in Cache.allCases {
                if variant != .ctc110m && (cache == .badTokenizer || cache == .noTokenizer) { continue }
                if cache == .unexpectedHead && (variant == .ctc110m || variant == .vad) { continue }
                if cache == .cancelled && variant == .vad { continue }
                Spy.cache = cache
                Spy.events = []
                do {
                    try await autoLoad(variant)
                } catch TranscriptionError.modelUnavailable(let model, _) {
                    Spy.events.append("model \(model)")
                } catch is CancellationError {
                    Spy.events.append("cancelled")
                } catch {
                    Spy.events.append(variant == .vad ? "undecided" : "setup failed")
                }
                if Spy.events != expected(variant, cache) {
                    print("Mismatch \(variant) \(cache) \(Spy.events)")
                    failures += 1
                }
                Spy.events = []
                try await install(variant)
                precondition(Spy.events == ["download \(variant.rawValue)"])
                cases += 2
            }
        }
        guard failures == 0 else { exit(1) }
        print("Offline model loading: \(cases) automatic and explicit actions")
    }
}
