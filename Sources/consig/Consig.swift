import AVFoundation
import Foundation

let usage = """
usage:
  consig listen [options]          listen to the mic (you) and system audio (them) live
  consig file <audio> [options]    transcribe and check a recorded file (speaker: them)
  consig permissions               show and request microphone / system audio access
  consig sessions                  list recorded sessions
  consig show [last|<name>]        print a session's transcript and verdicts

options:
  --lang <locale>        speech locale (default ja_JP)
  --reply <language>     language for verdicts (default Japanese)
  --model <model>        Claude model (default sonnet)
  --context <file>       background notes for this session (agenda, résumé, film title...)
  --batch <seconds>      how long to collect lines before asking Claude (default 6)
  --title <name>         session name used in the log file name
  --no-mic               do not capture the microphone
  --no-system            do not capture system audio
  --aec                  enable voice processing (echo cancellation) on the mic
  --no-advice            transcribe only, do not ask Claude
"""

struct Config {
    var command = ""
    var positional: [String] = []
    var locale = Locale(identifier: "ja_JP")
    var advisor = Advisor.Options()
    var title = "session"
    var mic = true
    var system = true
    var echoCancel = false
    var advice = true

    init(_ args: [String]) throws {
        var it = args.makeIterator()
        func value(_ flag: String) throws -> String {
            guard let v = it.next() else { throw ConsigError("\(flag) needs a value") }
            return v
        }
        while let arg = it.next() {
            switch arg {
            case "--lang": locale = Locale(identifier: try value(arg))
            case "--reply": advisor.replyLanguage = try value(arg)
            case "--model": advisor.model = try value(arg)
            case "--context":
                let path = try value(arg)
                advisor.context = try String(contentsOfFile: path, encoding: .utf8)
            case "--batch":
                guard let s = TimeInterval(try value(arg)), s > 0 else { throw ConsigError("--batch needs seconds") }
                advisor.batchSeconds = s
            case "--title": title = try value(arg)
            case "--no-mic": mic = false
            case "--no-system": system = false
            case "--aec": echoCancel = true
            case "--no-advice": advice = false
            case "-h", "--help": command = "help"
            default:
                if arg.hasPrefix("--") { throw ConsigError("unknown option \(arg)") }
                if command.isEmpty { command = arg } else { positional.append(arg) }
            }
        }
    }
}

@main
struct Consig {
    static func main() async {
        do {
            let config = try Config(Array(CommandLine.arguments.dropFirst()))
            if ["listen", "permissions"].contains(config.command) {
                Responsibility.disclaimIfNeeded()
            }
            switch config.command {
            case "permissions": try await permissions()
            case "listen": try await listen(config)
            case "file": try await file(config)
            case "sessions": try sessions()
            case "show": try show(config)
            default:
                print(usage)
                exit(config.command == "help" ? 0 : 2)
            }
        } catch {
            log("error: \(error)")
            exit(1)
        }
    }

    // MARK: - commands

    static func listen(_ config: Config) async throws {
        guard config.mic || config.system else { throw ConsigError("nothing to listen to") }
        if config.mic { try await Permissions.ensureMicrophone() }
        if config.system { try await Permissions.ensureSystemAudio() }
        let pipeline = try await Pipeline(config: config)
        var mic: MicCapture?
        var system: SystemAudioCapture?

        if config.mic {
            let transcriber = try await pipeline.addTranscriber(.me)
            let capture = MicCapture()
            try capture.start(echoCancel: config.echoCancel) { transcriber.feed($0) }
            mic = capture
        }
        if config.system {
            let transcriber = try await pipeline.addTranscriber(.them)
            let capture = SystemAudioCapture()
            try capture.start { transcriber.feed($0) }
            system = capture
        }
        log("listening (\(config.locale.identifier)). Ctrl-C to stop. log: \(pipeline.log.url.path)")

        await waitForInterrupt()
        log("stopping...")
        mic?.stop()
        system?.stop()
        await pipeline.finish()
    }

    static func file(_ config: Config) async throws {
        guard let path = config.positional.first else { throw ConsigError("file needs an audio path") }
        let audio = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        var config = config
        if config.title == "session" { config.title = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
        let pipeline = try await Pipeline(config: config)
        let transcriber = try await pipeline.addTranscriber(.them)
        let format = audio.processingFormat
        while audio.framePosition < audio.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else { break }
            try audio.read(into: buffer)
            if buffer.frameLength == 0 { break }
            transcriber.feed(buffer)
        }
        await pipeline.finish()
    }

    static func permissions() async throws {
        try? await Permissions.ensureMicrophone()
        try? await Permissions.ensureSystemAudio()
        Permissions.report()
    }

    static func sessions() throws {
        for url in try SessionLog.list() {
            let entries = (try? SessionLog.read(url)) ?? []
            let lines = entries.filter { $0.kind == "utterance" }.count
            let verdicts = entries.filter { $0.kind == "advice" }.count
            print("\(url.deletingPathExtension().lastPathComponent)  \(lines) lines, \(verdicts) verdicts")
        }
    }

    static func show(_ config: Config) throws {
        let all = try SessionLog.list()
        let key = config.positional.first ?? "last"
        let url = key == "last" ? all.last : all.first { $0.lastPathComponent.contains(key) }
        guard let url else { throw ConsigError("no session matching \(key)") }
        for entry in try SessionLog.read(url) {
            if let speaker = entry.speaker {
                Terminal.utterance(Utterance(at: entry.at, speaker: speaker, text: entry.text))
            } else {
                Terminal.advice(entry.text, at: entry.at)
            }
        }
    }

    static func waitForInterrupt() async {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var resumed = false
            var sources: [DispatchSourceSignal] = []
            for sig in [SIGINT, SIGTERM] {
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
                source.setEventHandler {
                    guard !resumed else { exit(130) }  // second Ctrl-C quits immediately
                    resumed = true
                    continuation.resume()
                }
                source.resume()
                sources.append(source)
            }
            Signals.keep = sources
        }
    }
}

enum Signals {
    nonisolated(unsafe) static var keep: [DispatchSourceSignal] = []
}

/// Wires transcribers -> terminal + session log + Claude.
final class Pipeline {
    let config: Config
    let log: SessionLog
    private let advisor: Advisor?
    private var transcribers: [LiveTranscriber] = []
    private var tasks: [Task<Void, Never>] = []

    init(config: Config) async throws {
        self.config = config
        log = try SessionLog(title: config.title)
        if config.advice {
            let advisor = Advisor(options: config.advisor)
            let log = self.log
            advisor.onAdvice = { text in
                Terminal.advice(text, at: Date())
                log.recordAdvice(text)
            }
            advisor.onActivity = { Terminal.activity($0) }
            try advisor.start()
            self.advisor = advisor
        } else {
            advisor = nil
        }
    }

    func addTranscriber(_ speaker: Speaker) async throws -> LiveTranscriber {
        let transcriber = try await LiveTranscriber(speaker: speaker, locale: config.locale)
        let log = self.log
        let advisor = self.advisor
        try await transcriber.start { text in
            let utterance = Utterance(at: Date(), speaker: speaker, text: text)
            Terminal.utterance(utterance)
            log.record(utterance)
            advisor?.submit(utterance)
        }
        transcribers.append(transcriber)
        return transcriber
    }

    func finish() async {
        for transcriber in transcribers { await transcriber.finish() }
        if let advisor {
            await advisor.drain()
            advisor.stop()
        }
        log.close()
        consig.log("saved \(log.url.path)")
    }
}
