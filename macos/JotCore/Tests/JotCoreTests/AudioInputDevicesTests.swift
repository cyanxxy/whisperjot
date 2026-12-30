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

import CoreAudio
import XCTest
@testable import JotCore

final class AudioInputDevicesTests: XCTestCase {
    private func device(
        id: AudioDeviceID = 42, streams: Bool = true,
        name: String? = "Studio Mic", uid: String? = nil,
        hidden: UInt32? = nil, alive: UInt32? = nil, canBeDefault: UInt32? = nil
    ) -> AudioInputDevices.Device? {
        AudioInputDevices.selectableDevice(id: id, hasInputStreams: streams) { selector in
            switch selector {
            case kAudioObjectPropertyName: return name
            case kAudioDevicePropertyDeviceUID: return uid
            default: XCTFail("Unexpected string property"); return nil
            }
        } flag: { selector, scope in
            switch (selector, scope) {
            case (kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal): return hidden
            case (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal): return alive
            case (kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyScopeInput): return canBeDefault
            default: XCTFail("Unexpected flag or scope"); return nil
            }
        }
    }

    func testPrivateRouteAggregateCanLeakThroughEitherNameOrUID() {
        XCTAssertNil(device(name: "CADefaultDeviceAggregate-98363-1"))
        XCTAssertNil(device(uid: "CADefaultDeviceAggregate-123-2", hidden: 0, alive: 1, canBeDefault: 1))
    }

    func testUserAggregatesAndVirtualInputsSurviveMissingOptionalProperties() {
        XCTAssertEqual(device(name: "Studio Aggregate", uid: "com.apple.audio.AggregateDevice-123")?.id, 42)
        XCTAssertEqual(device(name: "Virtual Mic")?.name, "Virtual Mic")
        XCTAssertNotNil(device(hidden: 0, alive: 1, canBeDefault: 1))
    }

    func testExcludesInvalidAndUnavailableInputs() {
        XCTAssertNil(device(id: kAudioObjectUnknown))
        XCTAssertNil(device(streams: false))
        XCTAssertNil(device(name: nil))
        XCTAssertNil(device(name: ""))
        XCTAssertNil(device(hidden: 2))
        XCTAssertNil(device(alive: 0))
        XCTAssertNil(device(canBeDefault: 0))
    }

    func testDeviceListChangesAreDistinctFromDefaultChanges() {
        XCTAssertNotEqual(Notification.Name.jotInputDevicesChanged, .jotDefaultInputChanged)
    }
}
