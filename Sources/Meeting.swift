import CoreAudio
import CoreMediaIO
import Foundation

/// Tells whether the owner is in a meeting right now. The screen is never locked during one.
/// Three signs count, any one is enough: a camera that is on, a microphone some app is
/// recording from, and a calendar event with other people or a video link (see `Health.meetings`).
enum Meeting {
    /// A short reason when a call is live on this Mac, nil otherwise. Asks the audio and camera
    /// systems who is recording; needs no permission and never opens the devices itself.
    static func live() -> String? {
        // Test homes only: a file stands in for a call, so the lock logic can be exercised.
        if ProcessInfo.processInfo.environment["FITLOCK_HOME"] != nil,
           FileManager.default.fileExists(atPath: Paths.stateDir.appendingPathComponent("test-meeting").path) {
            return "test file"
        }
        if cameraOn() { return "camera on" }
        if let app = microphoneUser() { return "microphone in use by \(app)" }
        return nil
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var a = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &out) == noErr else { return [] }
        return out
    }

    private static func flag(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var a = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr && value != 0
    }

    /// The bundle id of an app that is recording from any microphone, if one is.
    static func microphoneUser() -> String? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        for process in objects(system, kAudioHardwarePropertyProcessObjectList)
        where flag(process, kAudioProcessPropertyIsRunningInput) {
            var a = address(kAudioProcessPropertyBundleID)
            var name: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(process, &a, 0, nil, &size, &name) == noErr, let name {
                let id = name.takeRetainedValue() as String
                return id.isEmpty ? "an app" : id
            }
            return "an app"
        }
        return nil
    }

    static func cameraOn() -> Bool {
        let global = CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal)
        let main = CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        var list = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                                             mScope: global, mElement: main)
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &list, 0, nil, &size) == 0, size > 0 else { return false }
        var devices = [CMIODeviceID](repeating: 0, count: Int(size) / MemoryLayout<CMIODeviceID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &list, 0, nil, size, &used, &devices) == 0 else { return false }
        var running = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
                                                mScope: global, mElement: main)
        for device in devices {
            var value: UInt32 = 0
            if CMIOObjectGetPropertyData(device, &running, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &value) == 0,
               value != 0 { return true }
        }
        return false
    }
}
