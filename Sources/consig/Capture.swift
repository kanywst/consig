import AVFoundation
import CoreAudio
import ObjCGuard
import Synchronization

/// Delivers a captured buffer and the host time it was captured at (0 if unknown).
typealias AudioSink = (AVAudioPCMBuffer, UInt64) -> Void

/// Host time of the latest buffer, shared with the audio thread.
final class Beat: Sendable {
    let last = Atomic<UInt64>(0)
}

/// Counters the IOProc writes and the heartbeat reads.
final class IOStats: Sendable {
    let lastIO = Atomic<UInt64>(0)
    let lastSound = Atomic<UInt64>(0)
    let frames = Atomic<UInt64>(0)
    let windowStart = Atomic<UInt64>(0)
}

/// Microphone input: what the user says. Main-thread only: the configuration
/// change handler, the heartbeat and stop() all run there, so a restart can
/// never race with shutdown.
final class MicCapture {
    private var engine = AVAudioEngine()
    private var sink: AudioSink?
    private var echoCancel = false
    private var device: AudioDeviceID?
    private var observer: NSObjectProtocol?
    private var heartbeat: DispatchSourceTimer?
    private let beat = Beat()
    private var stopped = false
    private var restarting = false
    private var lastRestart = Date.distantPast

    @MainActor
    func start(echoCancel: Bool, device name: String?, sink: @escaping AudioSink) throws {
        self.echoCancel = echoCancel
        self.sink = sink
        if let name {
            guard let id = AudioDevices.input(matching: name) else {
                throw ConsigError("no input device matches \"\(name)\" (`consig devices` lists them)")
            }
            device = id
        }
        if !echoCancel, Route.outputIsSpeakers() {
            log("output is the built-in speakers: the mic will also hear the other side. Use headphones, or --aec.")
        }
        if AudioDevices.isBluetooth(device ?? AudioDevices.defaultInput()) {
            log("""
            the mic is a Bluetooth headset: opening it switches the headset to call quality for everything. \
            --mic <name> picks another input (`consig devices`).
            """)
        }
        try configure()
        // An engine can stop delivering buffers without any notification (a
        // device that went away mid-configuration); rebuild it then too.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped, !self.restarting else { return }
            let last = self.beat.last.load(ordering: .relaxed)
            guard last > 0, AudioDevices.secondsSince(hostTime: last) > 3,
                  Date().timeIntervalSince(self.lastRestart) > 10 else { return }
            self.restart("the mic stopped delivering audio")
        }
        timer.resume()
        heartbeat = timer
    }

    @MainActor
    func stop() {
        stopped = true
        heartbeat?.cancel()
        heartbeat = nil
        teardown()
    }

    private func configure() throws {
        let engine = AVAudioEngine()
        self.engine = engine
        // Plugging in a headset, AirPods connecting or the input changing stops
        // the engine; it is rebuilt from scratch on the new format.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.restart("audio input changed") }

        var failure: Error?
        let sink = self.sink
        let beat = self.beat
        let echoCancel = self.echoCancel
        let device = self.device
        let exception = ConsigCatchException {
            do {
                let input = engine.inputNode
                if var device, let unit = input.audioUnit {
                    try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                                   0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)),
                              "select input device")
                }
                if echoCancel, !input.isVoiceProcessingEnabled {
                    try input.setVoiceProcessingEnabled(true)
                    // Voice processing ducks other apps by default; keep the call as loud as allowed.
                    input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false,
                                                                                duckingLevel: .min)
                    // Echo cancellation needs the output side running as its reference.
                    _ = engine.mainMixerNode
                }
                let format = input.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else {
                    throw ConsigError("no microphone input available")
                }
                input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, when in
                    beat.last.store(mach_absolute_time(), ordering: .relaxed)
                    if Debug.enabled { Debug.level("mic", buffer) }
                    sink?(buffer, when.isHostTimeValid ? when.hostTime : 0)
                }
                engine.prepare()
                try engine.start()
            } catch {
                failure = error
            }
        }
        if let exception { throw ConsigError("mic: \(exception)") }
        if let failure { throw failure }
        beat.last.store(mach_absolute_time(), ordering: .relaxed)
    }

    private func teardown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        let engine = self.engine
        _ = ConsigCatchException {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    /// Debounced: a headset connecting fires several changes in a row, and the
    /// new route needs a moment before its format can be read.
    private func restart(_ reason: String, attempt: Int = 1) {
        guard !stopped else { return }
        if attempt == 1 {
            guard !restarting else { return }
            restarting = true
            lastRestart = Date()
            log("\(reason), restarting the mic")
        }
        teardown()
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 1 ? 0.3 : 0.5)) { [weak self] in
            guard let self, !self.stopped else { return }
            do {
                try self.configure()
                self.restarting = false
            } catch where attempt < 5 {
                self.restart(reason, attempt: attempt + 1)
            } catch {
                self.restarting = false
                log("mic restart failed: \(error)")
            }
        }
    }
}

/// System audio output (everything the Mac plays): what the other side says.
///
/// A process tap inside a private aggregate device that holds only the tap.
/// Adding the output device as a sub-device (as Apple's old sample does) pulls a
/// headset's mic stream into the aggregate ahead of the tap, so the IOProc sees
/// the mic instead of the call; a tap-only aggregate also keeps working when the
/// output device changes. The tap is rebuilt when its format changes (a Bluetooth
/// headset switching profiles), coreaudiod restarts, the output device changes,
/// or the IOProc stops being called.
final class SystemAudioCapture {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// Control work (build, teardown, listeners, heartbeat). The IOProc runs on
    /// its own queue: AudioDeviceStop waits for the IO thread, which dispatches
    /// synchronously, so stopping from the IOProc's queue can deadlock.
    private let queue = DispatchQueue(label: "consig.system-audio", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "consig.system-audio.io", qos: .userInteractive)
    private var sink: AudioSink?
    private let apps: [String]
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var heartbeat: DispatchSourceTimer?
    private var stopped = false
    private var badLayoutWarned = false
    private var builtAt = Date.distantPast
    private var lastStallRebuild = Date.distantPast
    private var format: AVAudioFormat?
    /// Set when the measured rate disagrees with what the tap reports.
    private var rateOverride: Double?
    private var rateRebuilds = 0

    private let stats = IOStats()
    private var heardSound = false
    private var silenceWarned = false

    /// `apps`: bundle IDs to capture instead of everything (macOS 26 taps).
    init(apps: [String] = []) {
        self.apps = apps
    }

    func start(sink: @escaping AudioSink) throws {
        self.sink = sink
        try queue.sync {
            try build()
            listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyServiceRestarted, "coreaudiod restarted")
            listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                   "output device changed")
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.checkHealth() }
            timer.resume()
            heartbeat = timer
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            heartbeat?.cancel()
            heartbeat = nil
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
        // Leave our own output out of the tap (only ever silent today, but a beep
        // or the --aec output path must never come back in as "them").
        let own = AudioDevices.processObject(pid: getpid()).map { [$0] } ?? []
        let description: CATapDescription
        if apps.isEmpty {
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: own)
        } else {
            description = CATapDescription(stereoMixdownOfProcesses: [])
            description.bundleIDs = apps
            description.isProcessRestoreEnabled = true
        }
        description.uuid = UUID()
        description.name = "consig"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tapID), "AudioHardwareCreateProcessTap")

        var formatAddress = Self.address(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &size, &asbd), "read tap format")
        let reported = asbd.mSampleRate
        if let rateOverride { asbd.mSampleRate = rateOverride }
        guard let format = AVAudioFormat(streamDescription: &asbd) else { throw ConsigError("unsupported tap format") }
        self.format = format

        // Not auto-started: the IO then runs (delivering zeros) even while
        // nothing plays, so "no callbacks" always means something broke, and
        // the host times stay continuous.
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "consig-tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
                  "AudioHardwareCreateAggregateDevice")
        if Debug.enabled {
            log("system tap: \(format) (tap reports \(reported) Hz, aggregate \(AudioDevices.nominalRate(aggregateID)) Hz)")
        }

        let expectedBuffers = format.isInterleaved ? 1 : Int(format.channelCount)
        let sink = self.sink
        let stats = self.stats
        stats.lastIO.store(0, ordering: .relaxed)
        stats.windowStart.store(0, ordering: .relaxed)
        stats.frames.store(0, ordering: .relaxed)
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { [weak self] _, inputData, inputTime, _, _ in
            let now = mach_absolute_time()
            stats.lastIO.store(now, ordering: .relaxed)
            guard let buffer = Self.tapBuffer(inputData, format: format, expectedBuffers: expectedBuffers) else {
                self?.warnBadLayout(inputData.pointee.mNumberBuffers)
                return
            }
            if stats.windowStart.load(ordering: .relaxed) == 0 { stats.windowStart.store(now, ordering: .relaxed) }
            stats.frames.add(UInt64(buffer.frameLength), ordering: .relaxed)
            if peakLevel(buffer) > 0 { stats.lastSound.store(now, ordering: .relaxed) }
            if Debug.enabled { Debug.level("system", buffer) }
            let time = inputTime.pointee
            sink?(buffer, time.mFlags.contains(.hostTimeValid) ? time.mHostTime : now)
        }, "AudioDeviceCreateIOProcIDWithBlock")
        try check(AudioDeviceStart(aggregateID, procID), "AudioDeviceStart")
        builtAt = Date()

        listen(tapID, kAudioTapPropertyFormat, "system audio format changed")
        listen(aggregateID, kAudioDevicePropertyNominalSampleRate, "system audio rate changed")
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
            listeners.removeAll { entry in
                guard entry.0 == aggregateID else { return false }
                var address = entry.1
                AudioObjectRemovePropertyListenerBlock(entry.0, &address, queue, entry.2)
                return true
            }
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

    /// Once a second: the IOProc still runs, the rate matches, and silence is
    /// not a missing permission.
    private func checkHealth() {
        guard !stopped else { return }
        let now = mach_absolute_time()
        let sinceBuild = Date().timeIntervalSince(builtAt)

        // The HAL can stop calling an IOProc without any error (after sleep,
        // a device that vanished mid-switch): rebuild, at most every 10 s.
        if sinceBuild > 3, Date().timeIntervalSince(lastStallRebuild) > 10 {
            let last = stats.lastIO.load(ordering: .relaxed)
            if aggregateID == kAudioObjectUnknown || last == 0 || AudioDevices.secondsSince(hostTime: last, now: now) > 3 {
                lastStallRebuild = Date()
                return rebuild("system audio stopped arriving")
            }
        }

        // Bluetooth headsets switch to call mode (16/24 kHz) without any device
        // change; if the frames per second disagree with the format, the
        // recognizer would hear sped-up or slowed-down speech.
        let start = stats.windowStart.load(ordering: .relaxed)
        if let format, start > 0 {
            let elapsed = AudioDevices.secondsSince(hostTime: start, now: now)
            if elapsed >= 10 {
                let measured = Double(stats.frames.load(ordering: .relaxed)) / elapsed
                stats.windowStart.store(0, ordering: .relaxed)
                stats.frames.store(0, ordering: .relaxed)
                if abs(measured - format.sampleRate) / format.sampleRate > 0.15, rateRebuilds < 3 {
                    rateRebuilds += 1
                    rateOverride = AudioDevices.nearestStandardRate(measured)
                    return rebuild(String(format: "system audio runs at %.0f Hz, not %.0f Hz", measured, format.sampleRate))
                }
            }
        }

        // An unauthorized process gets a tap that only ever carries silence, so
        // exact zeros while another app is playing are the sign of a revoked grant.
        if stats.lastSound.load(ordering: .relaxed) > 0 { heardSound = true }
        if !heardSound, !silenceWarned, sinceBuild > 10, AudioDevices.othersPlaying() {
            silenceWarned = true
            log("""
            other apps are playing but system audio is perfectly silent. Check that consig is allowed in \
            \(Permissions.systemAudioHelp) (`consig permissions` shows the status).
            """)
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
        queue.async { [weak self] in
            guard let self, !self.badLayoutWarned else { return }
            self.badLayoutWarned = true
            log("system audio arrived in an unexpected layout (\(count) buffers); it is being dropped")
        }
    }

    fileprivate static func address(_ selector: AudioObjectPropertySelector,
                                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}

/// Core Audio lookups shared by both captures and `consig devices`.
enum AudioDevices {
    static func secondsSince(hostTime: UInt64, now: UInt64 = mach_absolute_time()) -> Double {
        guard now > hostTime else { return 0 }
        return AVAudioTime.seconds(forHostTime: now) - AVAudioTime.seconds(forHostTime: hostTime)
    }

    static func nearestStandardRate(_ rate: Double) -> Double {
        [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000]
            .min { abs($0 - rate) < abs($1 - rate) }!
    }

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func array(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = SystemAudioCapture.address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = SystemAudioCapture.address(selector, scope: scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = SystemAudioCapture.address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func nominalRate(_ device: AudioObjectID) -> Double {
        var address = SystemAudioCapture.address(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        _ = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return rate
    }

    /// The Core Audio process object for a pid (not the pid itself).
    static func processObject(pid: pid_t) -> AudioObjectID? {
        var address = SystemAudioCapture.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object) == noErr,
              object != kAudioObjectUnknown else { return nil }
        return object
    }

    /// Whether any process other than this one is sending audio to an output.
    static func othersPlaying() -> Bool {
        let own = processObject(pid: getpid())
        return array(system, kAudioHardwarePropertyProcessObjectList).contains { object in
            object != own && uint32(object, kAudioProcessPropertyIsRunningOutput) == 1
        }
    }

    static func defaultInput() -> AudioDeviceID {
        var address = SystemAudioCapture.address(kAudioHardwarePropertyDefaultInputDevice)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device)
        return device
    }

    static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        guard let transport = uint32(device, kAudioDevicePropertyTransportType) else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    struct Input {
        let id: AudioDeviceID
        let name: String
        let uid: String
        let isDefault: Bool
    }

    static func inputs() -> [Input] {
        let fallback = defaultInput()
        return array(system, kAudioHardwarePropertyDevices).compactMap { id in
            var address = SystemAudioCapture.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0,
                  let name = string(id, kAudioObjectPropertyName),
                  let uid = string(id, kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix("consig") else { return nil }
            return Input(id: id, name: name, uid: uid, isDefault: id == fallback)
        }
    }

    /// Exact UID, exact name, then a unique case-insensitive part of a name.
    static func input(matching key: String) -> AudioDeviceID? {
        let all = inputs()
        if let hit = all.first(where: { $0.uid == key || $0.name == key }) { return hit.id }
        let partial = all.filter { $0.name.localizedCaseInsensitiveContains(key) }
        return partial.count == 1 ? partial[0].id : nil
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
    static let enabled = !["", "0", "false"].contains(ProcessInfo.processInfo.environment["CONSIG_DEBUG"] ?? "")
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
