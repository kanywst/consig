import AVFoundation
import CoreAudio

/// Microphone input: what the user says.
final class MicCapture {
    private let engine = AVAudioEngine()
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private var echoCancel = false
    private var observer: NSObjectProtocol?

    func start(echoCancel: Bool, onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        self.echoCancel = echoCancel
        self.onBuffer = onBuffer
        if !echoCancel, Route.outputIsSpeakers() {
            log("output is the built-in speakers: the mic will also hear the other side. Use headphones, or --aec.")
        }
        try configure()
        // Plugging in a headset, AirPods connecting or the input changing stops
        // the engine; build the tap again on the new format.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            log("audio input changed, restarting the mic")
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
            do { try self.configure() } catch { log("mic restart failed: \(error)") }
        }
    }

    private func configure() throws {
        let input = engine.inputNode
        if echoCancel, !input.isVoiceProcessingEnabled {
            try input.setVoiceProcessingEnabled(true)
            // Voice processing ducks other apps by default; keep the call as loud as allowed.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            // Echo cancellation needs the output side running as its reference.
            _ = engine.mainMixerNode
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw ConsigError("no microphone input available") }
        let onBuffer = self.onBuffer
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            if Debug.enabled { Debug.level("mic", buffer) }
            onBuffer?(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// System audio output (everything the Mac plays): what the other side says.
///
/// A global process tap inside a private aggregate device that holds only the
/// tap. Adding the output device as a sub-device (as Apple's old sample does)
/// pulls a headset's mic stream into the aggregate ahead of the tap, so the IOProc
/// sees the mic instead of the call; a tap-only aggregate also keeps working when
/// the output device changes. The tap is rebuilt when its format changes (a
/// Bluetooth headset switching profiles) or coreaudiod restarts.
final class SystemAudioCapture {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// Control work (build, teardown, listeners). The IOProc runs on its own
    /// queue: AudioDeviceStop waits for the IO thread, which dispatches
    /// synchronously, so stopping from the IOProc's queue can deadlock.
    private let queue = DispatchQueue(label: "consigliere.system-audio", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "consigliere.system-audio.io", qos: .userInteractive)
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var stopped = false
    private var badLayoutWarned = false

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        self.onBuffer = onBuffer
        try queue.sync {
            try build()
            listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyServiceRestarted, "coreaudiod restarted")
            listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                   "output device changed")
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            for (object, address, block) in listeners {
                var address = address
                AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
            }
            listeners.removeAll()
            teardown()
        }
    }

    // MARK: - queue-confined

    private func build() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.name = "consigliere"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tapID), "AudioHardwareCreateProcessTap")

        // The tap's own format is the truth; the aggregate's nominal rate can lie
        // (AirPods in call mode report 16/24 kHz while the tap delivers 48 kHz).
        var formatAddress = Self.address(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &size, &asbd), "read tap format")
        guard let format = AVAudioFormat(streamDescription: &asbd) else { throw ConsigError("unsupported tap format") }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "consigliere-tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
                  "AudioHardwareCreateAggregateDevice")

        let expectedBuffers = format.isInterleaved ? 1 : Int(format.channelCount)
        let onBuffer = self.onBuffer
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { [weak self] _, inputData, _, _, _ in
            guard let buffer = Self.tapBuffer(inputData, format: format, expectedBuffers: expectedBuffers) else {
                self?.warnBadLayout(inputData.pointee.mNumberBuffers)
                return
            }
            if Debug.enabled { Debug.level("system", buffer) }
            self?.watchForSilence(buffer)
            onBuffer?(buffer)
        }, "AudioDeviceCreateIOProcIDWithBlock")
        try check(AudioDeviceStart(aggregateID, procID), "AudioDeviceStart")

        listen(tapID, kAudioTapPropertyFormat, "system audio format changed")
    }

    /// The tap's buffers are the last ones in the list; anything before them
    /// would belong to a sub-device's input.
    private static func tapBuffer(_ list: UnsafePointer<AudioBufferList>, format: AVAudioFormat,
                                  expectedBuffers: Int) -> AVAudioPCMBuffer? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        if buffers.count == expectedBuffers {
            return AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list, deallocator: nil)
        }
        guard buffers.count > expectedBuffers else { return nil }
        let own = AudioBufferList.allocate(maximumBuffers: expectedBuffers)
        for i in 0..<expectedBuffers { own[i] = buffers[buffers.count - expectedBuffers + i] }
        // The copy into the analyzer format happens synchronously in the callback,
        // so pointing at the IOProc's memory is safe; free only the list itself.
        return AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: own.unsafePointer) { list in
            free(UnsafeMutableRawPointer(mutating: list))
        }
    }

    private func teardown() {
        if aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
            procID = nil
        }
        if tapID != kAudioObjectUnknown {
            listeners.removeAll { entry in
                guard entry.0 == tapID else { return false }
                var address = entry.1
                AudioObjectRemovePropertyListenerBlock(entry.0, &address, queue, entry.2)
                return true
            }
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func rebuild(_ reason: String) {
        guard !stopped else { return }
        log("\(reason), rebuilding the system audio tap")
        teardown()
        attemptBuild(1)
    }

    /// coreaudiod may need a moment after a restart or a device switch. Retries
    /// are scheduled rather than slept, so stop() is never kept waiting.
    private func attemptBuild(_ attempt: Int) {
        guard !stopped else { return }
        do {
            try build()
        } catch {
            teardown()  // a half-built tap or aggregate must not leak
            guard attempt < 10 else { return log("system audio tap could not be rebuilt: \(error)") }
            queue.asyncAfter(deadline: .now() + (attempt == 1 ? 0.25 : 1)) { [weak self] in
                self?.attemptBuild(attempt + 1)
            }
        }
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ reason: String) {
        var address = Self.address(selector)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.rebuild(reason) }
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr {
            listeners.append((object, address, block))
        }
    }

    private func warnBadLayout(_ count: UInt32) {
        guard !badLayoutWarned else { return }
        badLayoutWarned = true
        log("system audio arrived in an unexpected layout (\(count) buffers); it is being dropped")
    }

    // An unauthorized process gets a tap that only ever carries silence, so a long
    // run of exact zeros is the only sign of a revoked grant.
    private var silentSince: Date?
    private var heardSound = false
    private var warned = false

    private func watchForSilence(_ buffer: AVAudioPCMBuffer) {
        guard !heardSound, !warned else { return }
        if peakLevel(buffer) > 0 { heardSound = true; return }
        let start = silentSince ?? Date()
        silentSince = start
        if Date().timeIntervalSince(start) > 10 {
            warned = true
            log("""
            system audio has been perfectly silent for 10s. If something is playing, check that consig is allowed \
            in \(Permissions.systemAudioHelp) (`consig permissions` shows the status).
            """)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}

/// Where the Mac's sound is going, to warn when the mic will hear it.
enum Route {
    static func outputIsSpeakers() -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return false }

        address.mSelector = kAudioDevicePropertyTransportType
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr,
              transport == kAudioDeviceTransportTypeBuiltIn
        else { return false }

        // Built-in output is either the speakers or the headphone jack.
        address.mSelector = kAudioDevicePropertyDataSource
        address.mScope = kAudioDevicePropertyScopeOutput
        var source: UInt32 = 0
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &source) == noErr else { return true }
        return source != 0x6864_706E  // 'hdpn'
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
