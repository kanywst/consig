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

    init(speaker: Speaker, locale: Locale) async throws {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw ConsigError("on-device transcription does not support \(locale.identifier)")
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
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw ConsigError("no audio format available for the speech model")
        }
        targetFormat = format
        analyzer = SpeechAnalyzer(modules: [transcriber])
        (input, continuation) = AsyncStream<AnalyzerInput>.makeStream()
    }

    func start(onFinal: @escaping @Sendable (String) -> Void) async throws {
        let results = transcriber.results
        resultsTask = Task {
            do {
                for try await result in results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { onFinal(text) }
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
        guard let converted = convert(buffer) else { return }
        continuation.yield(AnalyzerInput(buffer: converted))
    }

    func finish() async {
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
