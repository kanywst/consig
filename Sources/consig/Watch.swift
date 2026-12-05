import CoreAudio
import Foundation

/// `consig watch`: waits in the background and starts a session when a call
/// app starts using a microphone, and saves it when the call ends.
enum CallDetector {
    /// Processes whose microphone use means a call. avconferenced carries
    /// FaceTime and Continuity (iPhone) calls; callservicesd phone calls.
    static let defaultApps = [
        "com.apple.avconferenced", "com.apple.telephonyutilities.callservicesd", "com.apple.FaceTime",
        "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams", "com.tinyspeck.slackmacgap",
        "com.hnc.Discord", "com.google.Chrome", "com.apple.Safari", "com.apple.WebKit.GPU",
        "org.mozilla.firefox", "com.microsoft.edgemac", "company.thebrowser.Browser", "Cisco-Systems.Spark",
        "jp.naver.line.mac", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram",
    ]

    /// Bundle IDs of other processes that have an input running now.
    static func appsUsingInput() -> Set<String> {
        let own = AudioDevices.processObject(pid: getpid())
        var found = Set<String>()
        for object in processObjects() where object != own {
            guard uint32(object, kAudioProcessPropertyIsRunningInput) == 1,
                  let bundle = string(object, kAudioProcessPropertyBundleID) else { continue }
            found.insert(bundle)
        }
        return found
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func processObjects() -> [AudioObjectID] {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    /// The call app using the mic, once it has done so for `settle` seconds
    /// (a voice memo or a quick dictation should not start a session).
    static func waitForCall(apps: Set<String>, settle: TimeInterval = 4) async -> String? {
        var since: Date?
        while !Stop.requested {
            if let app = appsUsingInput().intersection(apps).sorted().first {
                let start = since ?? Date()
                since = start
                if Date().timeIntervalSince(start) >= settle { return app }
            } else {
                since = nil
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return nil
    }

    /// Returns when no call app has used the mic for `quiet` seconds (a call
    /// on hold or a muted mic must not end the session), or on a stop request.
    static func waitForEnd(apps: Set<String>, quiet: TimeInterval = 45) async {
        var last = Date()
        while !Stop.requested, !Task.isCancelled {
            if !appsUsingInput().intersection(apps).isEmpty { last = Date() }
            if Date().timeIntervalSince(last) >= quiet { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
