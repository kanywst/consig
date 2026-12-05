import AVFoundation
import CoreAudio

/// Microphone input: what the user says.
final class MicCapture {
    private let engine = AVAudioEngine()

    func start(echoCancel: Bool, onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let input = engine.inputNode
        if echoCancel {
            try input.setVoiceProcessingEnabled(true)
            // Voice processing ducks every other app by default; keep the call audible.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { throw ConsigError("no microphone input available") }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            if Debug.enabled { Debug.level("mic", buffer) }
            onBuffer(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// System audio output (everything the Mac plays): what the other side says.
/// Uses a Core Audio process tap attached to a private aggregate device.
final class SystemAudioCapture {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "consigliere.system-audio", qos: .userInitiated)

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.name = "consigliere"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        try check(AudioHardwareCreateProcessTap(description, &tapID), "AudioHardwareCreateProcessTap")

        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &size, &asbd), "read tap format")
        guard let format = AVAudioFormat(streamDescription: &asbd) else {
            throw ConsigError("unsupported tap format")
        }

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "consigliere-tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
                  "AudioHardwareCreateAggregateDevice")

        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, inputData, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inputData, deallocator: nil)
            else { return }
            if Debug.enabled { Debug.level("system", buffer) }
            self?.watchForSilence(buffer)
            onBuffer(buffer)
        }, "AudioDeviceCreateIOProcIDWithBlock")

        try check(AudioDeviceStart(aggregateID, procID), "AudioDeviceStart")
    }

    // macOS hands an unauthorized process a tap that only ever carries
    // silence, so a long run of exact zeros is the only sign of a missing grant.
    private var startedAt: Date?
    private var heardSound = false
    private var warned = false

    private func watchForSilence(_ buffer: AVAudioPCMBuffer) {
        guard !heardSound, !warned else { return }
        if peakLevel(buffer) > 0 { heardSound = true; return }
        let start = startedAt ?? Date()
        startedAt = start
        if Date().timeIntervalSince(start) > 10 {
            warned = true
            log("""
            system audio has been perfectly silent for 10s. If something is playing, check that consig is allowed \
            in \(Permissions.systemAudioHelp) (`consig permissions` shows the status).
            """)
        }
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID),
                  "read default output device")

        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try check(AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &uid), "read output device UID")
        guard let uid else { throw ConsigError("output device has no UID") }
        return uid.takeRetainedValue() as String
    }
}

/// CONSIG_DEBUG=1 prints the peak input level of each source about once a second.
enum Debug {
    static let enabled = ProcessInfo.processInfo.environment["CONSIG_DEBUG"] != nil
    nonisolated(unsafe) private static var last: [String: Date] = [:]
    private static let lock = NSLock()

    static func level(_ source: String, _ buffer: AVAudioPCMBuffer) {
        let peak = peakLevel(buffer)
        lock.lock(); defer { lock.unlock() }
        if let t = last[source], Date().timeIntervalSince(t) < 1 { return }
        last[source] = Date()
        log("\(source): peak \(String(format: "%.4f", peak)) \(buffer.format)")
    }
}

func peakLevel(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let channels = buffer.floatChannelData else { return 0 }
    let interleaved = buffer.format.isInterleaved
    let count = Int(buffer.frameLength) * (interleaved ? Int(buffer.format.channelCount) : 1)
    let planes = interleaved ? 1 : Int(buffer.format.channelCount)
    var peak: Float = 0
    for c in 0..<planes {
        for i in 0..<count { peak = max(peak, abs(channels[c][i])) }
    }
    return peak
}
