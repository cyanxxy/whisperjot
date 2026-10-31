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

import PackageDescription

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
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts.git", from: "2.0.0"),
        // NVIDIA Parakeet TDT 0.6B v3 as CoreML on the Neural Engine, for the
        // on-device transcription option. Apache-2.0; no telemetry; its only
        // network use is the model download the user starts in Settings.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.7"),
    ],
    targets: [
        .target(
            name: "JotCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                "Sauce",
                "KeyboardShortcuts",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources"
        ),
        .testTarget(
            name: "JotCoreTests",
            dependencies: ["JotCore"],
            path: "Tests"
        ),
    ]
)
