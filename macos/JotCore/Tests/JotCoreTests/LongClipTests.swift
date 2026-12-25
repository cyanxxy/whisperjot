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

import XCTest
@testable import JotCore

/// The cuts and the recovery, also replayed by the Windows port.
final class SharedVectorLongClipTests: XCTestCase {

    struct Vector: Codable, Equatable {
        /// A stretch of sound at one level, alternating in sign.
        struct Stretch: Codable, Equatable {
            var samples: Int
            var level: Float
        }
        struct Window: Codable, Equatable {
            var architecture: String
            var reportedMilliseconds: Int
            var samples: Int?
        }
        struct Cut: Codable, Equatable {
            var name: String
            var clip: [Stretch]
            var window: Int
            var pieces: [Int]
        }
        struct Recovery: Codable, Equatable {
            var name: String
            var clip: [Stretch]
            var window: Int?
            /// The model stops early on anything longer, having written `partial`.
            var stopsAbove: Int
            var partial: String
            /// Each complete run writes how many samples it was given.
            var text: String
            var stoppedEarly: Bool
        }
        var windows: [Window]
        var cuts: [Cut]
        var recoveries: [Recovery]
    }

    private static func samples(_ clip: [Vector.Stretch]) -> [Float] {
        clip.flatMap { stretch in (0..<stretch.samples).map { $0.isMultiple(of: 2) ? stretch.level : -stretch.level } }
    }

    func testLongClipVectorMatchesSwift() throws {
        let second = LongClip.sampleRate
        func loud(_ seconds: Int) -> Vector.Stretch { .init(samples: seconds * second, level: 0.25) }
        let pause = Vector.Stretch(samples: second / 2, level: 0.001)
        let silence = Vector.Stretch(samples: 10 * second, level: 0)

        let windows = [
            ("cohere_asr", 400_000), ("cohere_asr", 0), ("cohere_asr", 20_000), ("sensevoice", 30_000), ("sensevoice", 0),
            ("qwen3_asr", 5_000_000), ("whisper", 0), ("parakeet", 0), ("gigaam", 0),
        ].map { architecture, reported in
            Vector.Window(
                architecture: architecture, reportedMilliseconds: reported,
                samples: LongClip.windowSamples(architecture: architecture, reportedMilliseconds: reported)
            )
        }
        let cuts: [(String, [Vector.Stretch], Int)] = [
            ("fits one window", [loud(10)], 10 * second),
            ("a pause near the window's end", [loud(27), pause, loud(20)], 30 * second),
            ("a pause too early to be searched", [loud(5), pause, loud(40)], 30 * second),
            ("no quieter spot at all", [loud(70)], 30 * second),
            ("a fragment left over", [loud(28), pause, loud(2)], 30 * second),
            ("a window shorter than the search", [loud(3), pause, loud(3)], 2 * second),
        ]
        let recoveries: [(String, [Vector.Stretch], Int?, Int, String)] = [
            ("nothing stops early", [loud(12)], nil, 60 * second, "cut"),
            ("split at the pause in the middle", [loud(14), pause, loud(15)], nil, 20 * second, "cut"),
            ("split twice", [loud(58)], nil, 20 * second, "cut"),
            ("too short to split", [loud(15)], nil, 1 * second, "cut short"),
            ("still stopping after every split", [loud(58)], nil, 1 * second, "a few words"),
            ("silent pieces are not run", [loud(19), silence, silence, silence, silence, loud(18)], 20 * second, 60 * second, "cut"),
            ("a fragment is padded", [loud(19), pause, loud(1)], 20 * second, 60 * second, "cut"),
        ]
        try SharedVectors.check("long-clip.json", generated: Vector(
            windows: windows,
            cuts: cuts.map { name, clip, window in
                .init(
                    name: name, clip: clip, window: window,
                    pieces: LongClip.pieces(of: Self.samples(clip), window: window).map(\.count)
                )
            },
            recoveries: try recoveries.map { name, clip, window, stopsAbove, partial in
                let result = try LongClip.transcribe(Self.samples(clip), window: window) { piece in
                    piece.count > stopsAbove
                        ? .init(text: partial, stoppedEarly: true) : .init(text: "\(piece.count)", stoppedEarly: false)
                }
                return .init(
                    name: name, clip: clip, window: window, stopsAbove: stopsAbove, partial: partial,
                    text: result.text, stoppedEarly: result.stoppedEarly
                )
            }
        ))
    }

    /// Every sample reaches the model exactly once, whatever the window.
    func testPiecesCoverEverySampleOnceWithinTheWindow() {
        let samples = (0..<200_000).map { Float(($0 * 7919) % 1000) / 1000 }
        for window in [1, 2, 3, 1_599, 1_600, 48_000, 199_999, 200_000] where window > 1_000 || samples.count / window < 250_000 {
            let clip = window < 1_000 ? Array(samples.prefix(5_000)) : samples
            let ranges = LongClip.pieces(of: clip, window: window)
            XCTAssertEqual(ranges.first?.lowerBound, 0)
            XCTAssertEqual(ranges.last?.upperBound, clip.count)
            for (range, next) in zip(ranges, ranges.dropFirst()) { XCTAssertEqual(range.upperBound, next.lowerBound) }
            XCTAssertTrue(ranges.allSatisfy { !$0.isEmpty && $0.count <= window }, "window \(window)")
        }
    }

    private struct Broken: Error {}

    private static let minute = [Float](repeating: 0.25, count: 60 * LongClip.sampleRate)

    /// A first decode that got further than its halves together is kept, even
    /// when the halves say they finished.
    func testSplittingNeverCostsWords() throws {
        for halvesStopEarly in [true, false] {
            let result = try LongClip.transcribe(Self.minute, window: nil) { piece in
                piece.count == Self.minute.count
                    ? .init(text: "everything it heard the first time, which was most of the minute", stoppedEarly: true)
                    : .init(text: "Thank you.", stoppedEarly: halvesStopEarly)
            }
            XCTAssertEqual(result, .init(text: "everything it heard the first time, which was most of the minute", stoppedEarly: true))
        }
    }

    func testAFailedRecoveryKeepsWhatTheFirstDecodeHeard() throws {
        let result = try LongClip.transcribe(Self.minute, window: nil) { piece in
            guard piece.count == Self.minute.count else { throw Broken() }
            return .init(text: "forty words", stoppedEarly: true)
        }
        XCTAssertEqual(result, .init(text: "forty words", stoppedEarly: true))
    }

    func testAFailedPieceCostsOnlyItsOwnWords() throws {
        var calls = 0
        let result = try LongClip.transcribe(Self.minute, window: 25 * LongClip.sampleRate) { _ in
            calls += 1
            if calls == 2 { throw Broken() }
            return .init(text: "piece \(calls)", stoppedEarly: false)
        }
        XCTAssertEqual(result, .init(text: "piece 1 piece 3", stoppedEarly: true))
    }

    /// Half a minute of speech answered with nothing is a hole in the text.
    func testAPieceWithAVoiceInItAndNoWordsMakesTheResultPartial() throws {
        for (level, missed) in [(Float(0.25), true), (0.001, false)] {
            let quietPart = [Float](repeating: level, count: 24 * LongClip.sampleRate)
            let clip = [Float](repeating: 0.25, count: 24 * LongClip.sampleRate) + quietPart
            var calls = 0
            let result = try LongClip.transcribe(clip, window: 25 * LongClip.sampleRate) { _ in
                calls += 1
                return .init(text: calls == 1 ? "the first half" : "", stoppedEarly: false)
            }
            XCTAssertEqual(result, .init(text: "the first half", stoppedEarly: missed))
        }
    }

    func testAClipWhoseEveryPieceFailsIsAFailure() {
        XCTAssertThrowsError(try LongClip.transcribe(Self.minute, window: 25 * LongClip.sampleRate) { _ in throw Broken() }) {
            XCTAssertTrue($0 is Broken)
        }
    }

    /// A dictation nobody wants any more stops, rather than reading as a piece that failed.
    func testCancellationIsNotSwallowed() {
        for window in [nil, 25 * LongClip.sampleRate] {
            var calls = 0
            XCTAssertThrowsError(try LongClip.transcribe(Self.minute, window: window) { _ in
                calls += 1
                if calls > 1 { throw CancellationError() }
                return .init(text: "words", stoppedEarly: true)
            }) { XCTAssertTrue($0 is CancellationError) }
        }
    }

    /// Out of time, the partial text in hand beats a recovery that misses the
    /// deadline. What is asked about is everything still to run, later pieces included.
    func testARecoveryThatCannotBeAffordedIsNotStarted() throws {
        var asked: [Int] = []
        let window = 25 * LongClip.sampleRate
        let result = try LongClip.transcribe(Self.minute, window: window, canAfford: {
            asked.append($0)
            return false
        }, run: { _ in .init(text: "words", stoppedEarly: true) })
        XCTAssertEqual(result, .init(text: "words words words", stoppedEarly: true))
        let pieces = LongClip.pieces(of: Self.minute, window: window).map(\.count)
        XCTAssertEqual(asked.first, Self.minute.count)
        XCTAssertEqual(asked.count, pieces.filter { $0 >= 2 * LongClip.minimumHalf }.count)
    }
}
