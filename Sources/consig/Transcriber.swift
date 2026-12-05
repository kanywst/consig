import AVFoundation
import Speech

/// Which on-device recognizer to use. SpeechTranscriber is built for long
/// conversational speech; DictationTranscriber is the older dictation model,
/// the only one that takes contextual strings (names and jargon from --terms).
enum SpeechEngine: String {
    case speech, dictation
}

/// A result, whichever engine produced it.
struct RecognizedText: Sendable {
    let text: String
    let start: CMTime
    let isFinal: Bool
}

/// On-device streaming transcription for one audio source (one speaker).
final class LiveTranscriber {
    let speaker: Speaker
    private let module: any SpeechModule
    private let results: AsyncThrowingStream<RecognizedText, Error>
    private let analyzer: SpeechAnalyzer
    private let context: [String]
    private let targetFormat: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private var converter: AVAudioConverter?
    private var resultsTask: Task<Void, Never>?
    /// Serializes feed() and finish(): the audio thread, a restarted capture and
    /// the shutdown flush must never use the converter at the same time.
    private let lock = NSLock()
    private var finished = false
    /// Wall-clock time of the analyzer's zero, so a result's range maps back to
    /// when the words were actually spoken.
    private var origin: Date?
    /// Host time (seconds) of the first buffer, for capture sources that have one.
    private var originHost: Double?
    /// Audio handed to the analyzer so far, in seconds of its timeline.
    private var fedSeconds = 0.0
    /// Converted buffers not yet taken by the analyzer (file mode backpressure).
    private var pending = 0

    init(speaker: Speaker, locale: Locale, partials: Bool = false, engine: SpeechEngine = .speech,
         contextualStrings: [String] = []) async throws {
        // supportedLocale(equivalentTo:) can echo back a tag it does not support,
        // so check it against the real list.
        let available: [Locale]
        let supported: Locale?
        switch engine {
        case .speech:
            available = await SpeechTranscriber.supportedLocales
            supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        case .dictation:
            available = await DictationTranscriber.supportedLocales
            supported = await DictationTranscriber.supportedLocale(equivalentTo: locale)
        }
        guard let supported, available.contains(where: { $0.identifier(.bcp47) == supported.identifier(.bcp47) }) else {
            let list = available.map(\.identifier).sorted().joined(separator: ", ")
            throw ConsigError("on-device transcription does not support \(locale.identifier). Supported: \(list)")
        }
        self.speaker = speaker
        switch engine {
        case .speech:
            let transcriber = SpeechTranscriber(
                locale: supported, transcriptionOptions: [],
                reportingOptions: partials ? [.volatileResults] : [], attributeOptions: [])
            module = transcriber
            results = Self.adapt(transcriber.results) { RecognizedText(text: String($0.text.characters), start: $0.range.start, isFinal: $0.isFinal) }
        case .dictation:
            let transcriber = DictationTranscriber(
                locale: supported, contentHints: [], transcriptionOptions: [],
                reportingOptions: partials ? [.volatileResults] : [], attributeOptions: [])
            module = transcriber
            results = Self.adapt(transcriber.results) { RecognizedText(text: String($0.text.characters), start: $0.range.start, isFinal: $0.isFinal) }
        }
        // Only DictationTranscriber reads contextual strings; Apple suggests at most ~100 short phrases.
        context = engine == .dictation ? Array(contextualStrings.prefix(100)) : []
        if await AssetInventory.status(forModules: [module]) != .installed,
           let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            log("downloading speech model for \(supported.identifier)...")
            try await request.downloadAndInstall()
            // downloadAndInstall can return once the download is only queued.
            var waited = 0
            while waited < 600, await AssetInventory.status(forModules: [module]) != .installed {
                try await Task.sleep(for: .milliseconds(500))
                waited += 1
            }
            guard await AssetInventory.status(forModules: [module]) == .installed else {
                throw ConsigError("speech model for \(supported.identifier) did not finish installing")
            }
        }
        // Reserved locales are not reclaimed by the system while space is low.
        _ = try? await AssetInventory.reserve(locale: supported)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw ConsigError("no audio format available for the speech model")
        }
        targetFormat = format
        // Keep the model loaded between the two sources and across restarts.
        analyzer = SpeechAnalyzer(modules: [module],
                                  options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        (input, continuation) = AsyncStream<AnalyzerInput>.makeStream()
    }

    private static func adapt<S: AsyncSequence & Sendable>(_ sequence: S, _ transform: @escaping @Sendable (S.Element) -> RecognizedText)
        -> AsyncThrowingStream<RecognizedText, Error> where S.Element: Sendable {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await element in sequence { continuation.yield(transform(element)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func start(onFinal: @escaping @Sendable (String, Date) -> Void,
               onPartial: (@Sendable (String) -> Void)? = nil) async throws {
        let results = self.results
        resultsTask = Task { [weak self] in
            do {
                for try await result in results {
                    let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard result.isFinal else {
                        if !text.isEmpty { onPartial?(text) }
                        continue
                    }
                    guard !text.isEmpty else { continue }
                    let origin = self?.originDate() ?? Date()
                    let offset = result.start.seconds
                    onFinal(text, offset.isFinite ? origin.addingTimeInterval(offset) : Date())
                }
            } catch {
                log("transcription error: \(error)")
            }
        }
        if !context.isEmpty {
            let analysis = AnalysisContext()
            analysis.contextualStrings[.general] = context
            try await analyzer.setContext(analysis)
        }
        try await analyzer.prepareToAnalyze(in: targetFormat)
        let counter = PendingCounter { [weak self] in self?.taken() }
        let counted = input.map { item -> AnalyzerInput in
            counter.taken()
            return item
        }
        try await analyzer.start(inputSequence: counted)
    }

    /// Called from the audio thread. The buffer may be backed by memory that is
    /// only valid during the callback, so it is converted (copied) right here.
    ///
    /// `hostTime` is when the buffer was captured. Capture stops delivering
    /// while a device restarts or (for a tap) while nothing plays; without it
    /// the analyzer would treat the next buffer as following straight on, and
    /// every later line would be stamped too early. With it, a jump in host
    /// time is passed on as the buffer's start time.
    func feed(_ buffer: AVAudioPCMBuffer, hostTime: UInt64? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        var startTime: CMTime?
        if let hostTime, hostTime > 0 {
            let host = AVAudioTime.seconds(forHostTime: hostTime)
            if let originHost {
                let at = host - originHost
                if at - fedSeconds > 0.25 {
                    startTime = CMTime(seconds: at, preferredTimescale: 48_000)
                    fedSeconds = at
                }
            } else {
                originHost = host
                let age = AVAudioTime.seconds(forHostTime: mach_absolute_time()) - host
                origin = Date().addingTimeInterval(-max(0, age))
            }
        }
        if origin == nil { origin = Date() }
        guard let converted = convert(buffer) else { return }
        fedSeconds += Double(converted.frameLength) / targetFormat.sampleRate
        pending += 1
        continuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: startTime))
    }

    private func taken() {
        lock.lock(); defer { lock.unlock() }
        pending -= 1
    }

    /// For sources that can produce audio faster than real time (files): waits
    /// until the analyzer has caught up, so a long recording is not held in memory.
    func waitForRoom(maxPending: Int = 32) async {
        while true {
            let backlog = lock.withLock { pending }
            if backlog <= maxPending { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func originDate() -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return origin
    }

    func finish() async {
        lock.withLock { flush() }
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            log("finalize error: \(error)")
        }
        await resultsTask?.value
    }

    /// Under the lock: no feed() can run between the converter flush and the end of input.
    private func flush() {
        if !finished {
            finished = true
            // Flush what the sample-rate converter still holds (~100 ms of audio).
            if let converter, let tail = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 8192) {
                var error: NSError?
                let status = converter.convert(to: tail, error: &error) { _, inputStatus in
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if status != .error, tail.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: tail)) }
            }
            continuation.finish()
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0 else { return nil }
        if converter == nil || converter!.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
            converter?.downmix = true
        }
        guard let converter else { return nil }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, out.frameLength > 0 else { return nil }
        return out
    }
}

/// Lets the analyzer's input sequence report each buffer it takes.
private final class PendingCounter: @unchecked Sendable {
    let taken: () -> Void
    init(_ taken: @escaping () -> Void) { self.taken = taken }
}
