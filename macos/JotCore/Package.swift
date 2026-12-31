// swift-tools-version: 6.0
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
import PackageDescription

// The GGUF transcription models (Whisper, Qwen3-ASR, SenseVoice, GigaAM, …)
// run on transcribe.cpp, whose native code is a prebuilt xcframework rather
// than sources: ggml-metal is Objective-C and has to arrive as a dynamic
// framework so dyld registers its image, which `macos/scripts/build-transcribe.sh`
// explains in full.
//
// It is OPTIONAL by construction. The framework is ~9 MB of machine code, it
// is gitignored, and a clean clone has never run the build script — so the
// package only gains the dependency when the file is actually there, and the
// GGUF engine compiles behind `JOT_GGUF`. Without it everything else builds
// and every test runs; with it, one more transcription service appears.
let ggufFramework = "../build/TranscribeCpp.xcframework"
// TinyASR is a separate Rust static library. Neither engine needs the other.
let tinyASRFramework = "../build/TinyASR.xcframework"
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let hasGGUF = FileManager.default.fileExists(atPath: root.appendingPathComponent(ggufFramework).standardizedFileURL.path)
let hasTinyASR = FileManager.default.fileExists(atPath: root.appendingPathComponent(tinyASRFramework).standardizedFileURL.path)
let nativeSettings: [SwiftSetting] = (hasGGUF ? [.define("JOT_GGUF")] : [])
    + (hasTinyASR ? [.define("JOT_TINYASR")] : [])

// Tools 6.0 puts both targets in the Swift 6 language mode, which is the point:
// data-race safety is checked, not advisory. See AudioCaptureEngine for the one
// place that checking has to be taken on trust, and why.
let package = Package(
    name: "JotCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "JotCore", targets: ["JotCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/Clipy/Sauce.git", from: "2.2.0"),
        // NVIDIA Parakeet TDT 0.6B v3 as CoreML on the Neural Engine, for the
        // on-device transcription option. Apache-2.0; no telemetry; its only
        // network use is a model download the user starts in Settings.
        // The coverage check relies on one transcription update for each
        // successful center. Review the upstream window loop and repeat the
        // seam probe before changing this version (verified 2026-12-31).
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5"),
    ],
    targets: [
        .target(
            name: "JotCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                "Sauce",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ] + (hasGGUF ? [Target.Dependency.target(name: "CTranscribe")] : [])
                + (hasTinyASR ? [Target.Dependency.target(name: "CTinyASR")] : []),
            path: "Sources",
            swiftSettings: nativeSettings,
            linkerSettings: hasGGUF
                ? [
                    .linkedLibrary("c++"),
                    .linkedLibrary("z"),
                    .linkedFramework("Accelerate"),
                    .linkedFramework("Metal"),
                    .linkedFramework("MetalKit"),
                ]
                : []
        ),
        .testTarget(
            name: "JotCoreTests",
            dependencies: ["JotCore"],
            path: "Tests",
            swiftSettings: nativeSettings
        ),
    ] + (hasGGUF ? [Target.binaryTarget(name: "CTranscribe", path: ggufFramework)] : [])
        + (hasTinyASR ? [Target.binaryTarget(name: "CTinyASR", path: tinyASRFramework)] : [])
)
