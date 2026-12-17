import CoreAudio
import Foundation

/// Reads and sets the macOS default input device (kAudioHardwarePropertyDefaultInputDevice).
enum CoreAudioInput {
    static let airMicUID = "AirMic_UID"

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultInput() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return err == noErr && dev != kAudioObjectUnknown ? dev : nil
    }

    @discardableResult
    static func setDefaultInput(_ dev: AudioObjectID) -> Bool {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var d = dev
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                          UInt32(MemoryLayout<AudioObjectID>.size), &d) == noErr
    }

    static func device(uid: String) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cf = uid as CFString
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = withUnsafePointer(to: &cf) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), $0, &size, &dev)
        }
        return err == noErr && dev != kAudioObjectUnknown ? dev : nil
    }

    static func string(_ dev: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    static func uid(_ dev: AudioObjectID) -> String? { string(dev, kAudioDevicePropertyDeviceUID) }
    static func name(_ dev: AudioObjectID) -> String? { string(dev, kAudioObjectPropertyName) }

    /// All devices that have input channels.
    static func inputDevices() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { inputChannels($0) > 0 }
    }

    static func inputChannels(_ dev: AudioObjectID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Switches the system input to AirMic while a phone is connected and puts the previous device back afterwards.
/// The previous device's UID is persisted, so a crash or force-quit is repaired on next launch.
final class InputSwitcher {
    private let key = "previousInputUID"
    private(set) var switched = false

    init() { restoreIfLeftOver() }

    func switchToAirMic() {
        guard !switched, let airmic = CoreAudioInput.device(uid: CoreAudioInput.airMicUID),
              let current = CoreAudioInput.defaultInput() else { return }
        if current != airmic, let prevUID = CoreAudioInput.uid(current) {
            UserDefaults.standard.set(prevUID, forKey: key)
        }
        switched = CoreAudioInput.setDefaultInput(airmic)
    }

    /// Restores only if AirMic is still the default: never override a choice the user made meanwhile.
    func restore() {
        defer { switched = false; UserDefaults.standard.removeObject(forKey: key) }
        guard let prevUID = UserDefaults.standard.string(forKey: key),
              let prev = CoreAudioInput.device(uid: prevUID),
              let airmic = CoreAudioInput.device(uid: CoreAudioInput.airMicUID),
              CoreAudioInput.defaultInput() == airmic else { return }
        CoreAudioInput.setDefaultInput(prev)
    }

    private func restoreIfLeftOver() {
        if UserDefaults.standard.string(forKey: key) != nil { restore() }
    }
}
