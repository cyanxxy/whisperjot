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
import Foundation

public extension Notification.Name {
    /// The system default input device changed (AirPods connected, headset
    /// unplugged, picker used). Anything holding device-specific state — a
    /// prewarmed capture graph, a menu checkmark — must refresh.
    static let jotDefaultInputChanged = Notification.Name("com.ammaar.jot.default-input-changed")
}

/// Enumerates input devices and gets/sets the SYSTEM default input.
///
/// Deliberately system-level: engine-level device pinning (AU property or
/// AUAudioUnit.setDeviceID) silently kills the AVAudioEngine tap on macOS 26 —
/// probed, do not reintroduce. Jot always records from the system default;
/// the menu's Microphone picker simply moves that default, exactly like
/// Control Center's input picker.
public enum AudioInputDevices {
    public struct Device: Identifiable, Equatable, Sendable {
        public let id: AudioDeviceID
        public let name: String
    }

    public static func list() -> [Device] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size) == noErr else {
            return []
        }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard !ids.isEmpty,
              AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        let count = min(ids.count, Int(size) / MemoryLayout<AudioDeviceID>.size)
        return ids.prefix(count).compactMap { id in
            guard hasInputStreams(id), let name = name(of: id) else { return nil }
            return Device(id: id, name: name)
        }
    }

    private static let monitorLock = NSLock()
    private nonisolated(unsafe) static var monitoringStarted = false

    /// Signal, never poll: CoreAudio tells us when the default input moves.
    /// Idempotent so duplicate listeners are never registered.
    public static func startMonitoringDefaultChanges() {
        let shouldStart = monitorLock.withLock { () -> Bool in
            guard !monitoringStarted else { return false }
            monitoringStarted = true
            return true
        }
        guard shouldStart else { return }
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(systemObject, &address, DispatchQueue.main) { _, _ in
            NotificationCenter.default.post(name: .jotDefaultInputChanged, object: nil)
        }
    }

    public static func currentDefaultID() -> AudioDeviceID? {
        let id: AudioDeviceID? = property(of: systemObject, selector: kAudioHardwarePropertyDefaultInputDevice)
        return id.flatMap { $0 != 0 ? $0 : nil }
    }

    /// Name of whatever the engine will actually record from right now.
    public static func currentDefaultName() -> String? {
        currentDefaultID().flatMap(name(of:))
    }

    /// How the default input is attached — built-in, Bluetooth, USB, etc.
    public static func transportDescription() -> String {
        guard let device = currentDefaultID() else { return "no-device" }
        guard let transport: UInt32 = property(of: device, selector: kAudioDevicePropertyTransportType) else {
            return "unknown"
        }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "built-in"
        case kAudioDeviceTransportTypeBluetooth: return "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "bluetooth-le"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless: return "continuity"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI: return "display"
        case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
        case kAudioDeviceTransportTypeAirPlay: return "airplay"
        default: return "other"
        }
    }

    /// The device's current nominal sample rate — what a prepared graph's tap
    /// format must still match before it is started.
    static func nominalSampleRate(of device: AudioDeviceID) -> Double? {
        guard let rate: Float64 = property(of: device, selector: kAudioDevicePropertyNominalSampleRate), rate > 0 else {
            return nil
        }
        return rate
    }

    @discardableResult
    public static func setDefault(id: AudioDeviceID) -> Bool {
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        var deviceID = id
        let status = AudioObjectSetPropertyData(
            systemObject, &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &deviceID
        )
        if status != noErr {
            Log.audio.error("AudioInputDevices: set default failed (\(status))")
        }
        return status == noErr
    }

    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func property<T>(
        of object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> T? {
        var address = address(selector, scope: scope)
        let expectedSize = UInt32(MemoryLayout<T>.size)
        var size = expectedSize
        return withUnsafeTemporaryAllocation(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment) { buffer in
            guard let base = buffer.baseAddress else { return nil }
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, base) == noErr,
                  size == expectedSize else {
                return nil
            }
            return base.load(as: T.self)
        }
    }

    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func name(of id: AudioDeviceID) -> String? {
        var address = address(kAudioObjectPropertyName)
        var cfName: Unmanaged<CFString>?
        let expectedSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var size = expectedSize
        let status = withUnsafeMutablePointer(to: &cfName) { ptr in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, size == expectedSize, let retained = cfName else {
            return nil
        }
        return retained.takeRetainedValue() as String
    }
}
