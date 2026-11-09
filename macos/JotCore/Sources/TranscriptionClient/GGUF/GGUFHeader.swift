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

import Foundation

/// A GGUF model file's header: what it claims to be, read without loading it.
///
/// Why read it ourselves rather than let the engine do it: a model the user
/// picked may be the wrong family, the wrong quantisation, or not a model at
/// all, and the engine's answer to that is to fail somewhere inside a
/// dictation. The header says enough to refuse it up front — which is how Hex
/// handles imports too ("GGUF imports checked from their header alone").
///
/// Everything here is bounded. The file is untrusted input: a byte count in
/// it that says four billion must not become a four-billion-byte allocation,
/// so every length is checked against a cap before anything is reserved, and
/// the reader stops at `Limits.headerBytes` whatever the file claims.
///
/// The layout is read from ggml's own source, not from a specification
/// summary (`ggml/include/gguf.h` and `ggml/src/gguf.cpp` in transcribe.cpp,
/// checked 2026-11-08):
///
///     magic "GGUF" (4 bytes) | version u32 | tensor_count i64 | kv_count i64
///     kv_count × ( key:string, type:u32, value )
///     tensor_count × ( name:string, n_dims:u32, dims:u64×n_dims, type:u32, offset:u64 )
///
/// where a string is a u64 byte count followed by that many UTF-8 bytes, and
/// all integers are little-endian.
public struct GGUFHeader: Equatable, Sendable {
    public var version: UInt32
    public var tensorCount: Int
    /// `general.architecture` — the model family the engine dispatches on
    /// ("parakeet", "whisper", "qwen3_asr", …). The one field that decides
    /// whether a file can run at all.
    public var architecture: String?
    public var name: String?
    public var author: String?
    public var organization: String?
    public var license: String?
    public var repositoryURL: String?
    /// `general.languages`, when the publisher recorded it.
    public var languages: [String]
    /// The distinct ggml tensor types the file stores, named ("F32", "Q8_0").
    /// A type outside what a build's backend compiled shaders for aborts the
    /// run inside ggml, so it is worth knowing before loading.
    public var tensorTypes: Set<String>

    public enum Limits {
        /// Enough for every catalog model (the largest uses a few hundred
        /// metadata entries) and far below anything that could exhaust memory.
        public static let keyValuePairs = 4_096
        /// One metadata string. Vocabularies live in arrays, not single
        /// strings, so nothing legitimate approaches this.
        public static let stringBytes = 1 << 16
        /// Tensor descriptors. Catalog models run to a few hundred.
        public static let tensors = 200_000
        /// Entries in one metadata array (a vocabulary is the big one).
        public static let arrayCount = 1 << 20
        /// Hard stop on how far into the file the header may run.
        public static let headerBytes = 64 << 20
    }

    public enum Failure: Error, Equatable {
        case unreadable
        /// Not a GGUF file at all.
        case notGGUF
        /// GGUF v1 is gone and a future version may have moved things.
        case unsupportedVersion(UInt32)
        /// A length or count in the file is beyond what we will allocate.
        case implausible(String)
        /// The file ends in the middle of the header.
        case truncated
    }

    // MARK: - Reading

    public static func read(at url: URL) throws -> GGUFHeader {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw Failure.unreadable }
        defer { try? handle.close() }
        var reader = Reader(handle: handle)

        guard let magic = try reader.bytes(4) else { throw Failure.truncated }
        guard magic.elementsEqual([0x47, 0x47, 0x55, 0x46]) else { throw Failure.notGGUF }

        let version = try reader.u32()
        // v1 is refused by ggml itself; v2 and v3 share this layout.
        guard version == 2 || version == 3 else { throw Failure.unsupportedVersion(version) }

        let tensorCount = try reader.count(limit: Limits.tensors, what: "tensors")
        let kvCount = try reader.count(limit: Limits.keyValuePairs, what: "metadata entries")

        var header = GGUFHeader(
            version: version, tensorCount: tensorCount, languages: [], tensorTypes: []
        )
        for _ in 0..<kvCount {
            let key = try reader.string()
            let value = try reader.value(type: try reader.u32())
            switch key {
            case "general.architecture": header.architecture = value.asString
            case "general.name": header.name = value.asString
            case "general.author": header.author = value.asString
            case "general.organization": header.organization = value.asString
            case "general.license": header.license = value.asString
            case "general.repo_url": header.repositoryURL = value.asString
            case "general.languages": header.languages = value.asStrings
            default: break
            }
        }
        for _ in 0..<tensorCount {
            _ = try reader.string() // name
            let dimensions = try reader.u32()
            guard dimensions <= 8 else { throw Failure.implausible("\(dimensions) tensor dimensions") }
            for _ in 0..<dimensions { _ = try reader.u64() }
            header.tensorTypes.insert(Self.typeName(try reader.u32()))
            _ = try reader.u64() // offset
        }
        return header
    }

    /// ggml's type numbering, from `ggml/include/ggml.h`. Only the types a
    /// transcription model actually stores are named; anything else is
    /// reported by number so a log still says what it was.
    static func typeName(_ raw: UInt32) -> String {
        switch raw {
        case 0: return "F32"
        case 1: return "F16"
        case 2: return "Q4_0"
        case 6: return "Q5_0"
        case 7: return "Q5_1"
        case 8: return "Q8_0"
        case 30: return "BF16"
        default: return "type\(raw)"
        }
    }

    // MARK: - Bounded reading

    /// Reads forward through the header, counting every byte so a file that
    /// describes an endless header stops at a known place.
    struct Reader {
        let handle: FileHandle
        private var consumed = 0

        init(handle: FileHandle) { self.handle = handle }

        mutating func bytes(_ count: Int) throws -> Data? {
            guard count >= 0 else { throw Failure.implausible("negative length") }
            // Zero bytes is an empty result, never an end of file:
            // `read(upToCount: 0)` answers nil on Darwin, which this reader
            // would take for a truncated header. Empty metadata is
            // legitimate — Whisper's token list holds exactly one empty
            // string (index 50256), which made every Whisper GGUF in the
            // catalog read as truncated and be refused after an 886 MB
            // download. An empty array does the same through `skip(0)`.
            if count == 0 { return Data() }
            guard consumed + count <= Limits.headerBytes else {
                throw Failure.implausible("header past \(Limits.headerBytes) bytes")
            }
            guard let data = try? handle.read(upToCount: count), data.count == count else {
                return nil
            }
            consumed += count
            return data
        }

        mutating func skip(_ count: Int) throws {
            guard try bytes(count) != nil else { throw Failure.truncated }
        }

        mutating func u32() throws -> UInt32 {
            guard let data = try bytes(4) else { throw Failure.truncated }
            return data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        }

        mutating func u64() throws -> UInt64 {
            guard let data = try bytes(8) else { throw Failure.truncated }
            return data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
        }

        /// A u64 count, refused when it is beyond `limit` — checked BEFORE it
        /// is used to size anything.
        mutating func count(limit: Int, what: String) throws -> Int {
            let raw = try u64()
            guard raw <= UInt64(limit) else { throw Failure.implausible("\(raw) \(what)") }
            return Int(raw)
        }

        mutating func string() throws -> String {
            let length = try count(limit: Limits.stringBytes, what: "bytes of text")
            guard let data = try bytes(length) else { throw Failure.truncated }
            // Invalid UTF-8 is not fatal: the file may still be a usable
            // model, and this is only metadata.
            return String(decoding: data, as: UTF8.self)
        }

        mutating func value(type: UInt32) throws -> Value {
            switch type {
            case 0, 1: try skip(1); return .other          // u8 / i8
            case 2, 3: try skip(2); return .other          // u16 / i16
            case 4, 5, 6: try skip(4); return .other       // u32 / i32 / f32
            case 7: try skip(1); return .other             // bool
            case 8: return .string(try string())
            case 9: return try array()
            case 10, 11, 12: try skip(8); return .other    // u64 / i64 / f64
            default: throw Failure.implausible("metadata type \(type)")
            }
        }

        private mutating func array() throws -> Value {
            let elementType = try u32()
            let count = try count(limit: Limits.arrayCount, what: "array entries")
            // Only arrays of text are kept (`general.languages`); the rest are
            // stepped over by width so a vocabulary costs no memory.
            if elementType == 8 {
                var strings: [String] = []
                // Reserve nothing up front: the count is the file's claim, and
                // the strings themselves are still bounded by `headerBytes`.
                for _ in 0..<count { strings.append(try string()) }
                return .strings(strings)
            }
            guard let width = Self.width(of: elementType) else {
                throw Failure.implausible("array of metadata type \(elementType)")
            }
            try skip(width * count)
            return .other
        }

        static func width(of type: UInt32) -> Int? {
            switch type {
            case 0, 1, 7: return 1
            case 2, 3: return 2
            case 4, 5, 6: return 4
            case 10, 11, 12: return 8
            default: return nil
            }
        }
    }

    enum Value {
        case string(String)
        case strings([String])
        case other

        var asString: String? {
            if case .string(let value) = self { return value }
            return nil
        }

        var asStrings: [String] {
            switch self {
            case .strings(let values): return values
            // A single comma- or space-separated string is how some
            // publishers write a language list.
            case .string(let value):
                return value
                    .split(whereSeparator: { $0 == "," || $0 == " " })
                    .map { String($0) }
                    .filter { !$0.isEmpty }
            case .other: return []
            }
        }
    }
}
