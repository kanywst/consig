import AVFoundation
import Speech

/// On-device streaming transcription for one audio source (one speaker).
final class LiveTranscriber {
    let speaker: Speaker
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let targetFormat: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private var converter: AVAudioConverter?
    private var resultsTask: Task<Void, Never>?
    /// Wall-clock time of the first buffer: the analyzer's timeline starts there,
    /// so a result's range maps back to when the words were actually spoken.
    private let clock = NSLock()
    private var origin: Date?

    init(speaker: Speaker, locale: Locale) async throws {
        // supportedLocale(equivalentTo:) can echo back a tag it does not support,
        // so check it against the real list.
        let available = await SpeechTranscriber.supportedLocales
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale),
              available.contains(where: { $0.identifier(.bcp47) == supported.identifier(.bcp47) })
        else {
            let list = available.map(\.identifier).sorted().joined(separator: ", ")
            throw ConsigError("on-device transcription does not support \(locale.identifier). Supported: \(list)")
        }
        self.speaker = speaker
        transcriber = SpeechTranscriber(
            locale: supported,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [])
        if await AssetInventory.status(forModules: [transcriber]) != .installed,
           let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            log("downloading speech model for \(supported.identifier)...")
            try await request.downloadAndInstall()
            // downloadAndInstall can return once the download is only queued.
            var waited = 0
            while waited < 600, await AssetInventory.status(forModules: [transcriber]) != .installed {
                try await Task.sleep(for: .milliseconds(500))
                waited += 1
            }
            guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
                throw ConsigError("speech model for \(supported.identifier) did not finish installing")
            }
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw ConsigError("no audio format available for the speech model")
        }
        targetFormat = format
        analyzer = SpeechAnalyzer(modules: [transcriber])
        (input, continuation) = AsyncStream<AnalyzerInput>.makeStream()
    }

    func start(onFinal: @escaping @Sendable (String, Date) -> Void) async throws {
        let results = transcriber.results
        resultsTask = Task { [weak self] in
            do {
                for try await result in results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let origin = self?.originDate() ?? Date()
                    let offset = result.range.start.seconds
                    onFinal(text, offset.isFinite ? origin.addingTimeInterval(offset) : Date())
                }
            } catch {
                log("transcription error: \(error)")
            }
        }
        try await analyzer.prepareToAnalyze(in: targetFormat)
        try await analyzer.start(inputSequence: input)
    }

    /// Called from the audio thread. The buffer may be backed by memory that is
    /// only valid during the callback, so it is converted (copied) right here.
    func feed(_ buffer: AVAudioPCMBuffer) {
        clock.lock()
        if origin == nil { origin = Date() }
        clock.unlock()
        guard let converted = convert(buffer) else { return }
        continuation.yield(AnalyzerInput(buffer: converted))
    }

    private func originDate() -> Date? {
        clock.lock()
        defer { clock.unlock() }
        return origin
    }

    func finish() async {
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
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            log("finalize error: \(error)")
        }
        await resultsTask?.value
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
