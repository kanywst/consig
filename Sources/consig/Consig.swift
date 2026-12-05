import AVFoundation
import Foundation

let usage = """
usage:
  consig listen [options]          listen to the mic (you) and system audio (them) live
  consig watch [options]           wait for a call app to use the mic, then listen until the call ends
  consig file <audio> [options]    transcribe and check a recording (speaker: them; --stereo: L=you, R=them)
  consig replay <session>          run the fact-check again on a saved session's transcript
  consig notes [last|<name>]       summary, next steps, corrections and a follow-up draft for a session
  consig eval [file]               score the verifier on labelled claims (default eval/claims.jsonl)
  consig permissions               show and request microphone / system audio access
  consig devices                   list microphones (for --mic)
  consig sessions                  list saved sessions
  consig show [last|<name>]        print a session's transcript and findings (--json for raw entries)
  consig search <text>             search every saved session
  consig export [last|<name>]      print a session as Markdown
  consig prune --days <n>          delete sessions older than n days
  consig consent                   print a recording notice to read or paste to the other side
  consig mcp                       serve saved sessions to Claude Code over MCP (read-only)

options:
  --lang <locale>        speech locale (default ja_JP)
  --lang-them <locale>   speech locale for the other side, when it differs
  --reply <language>     language for findings (default Japanese)
  --model <model>        model that verifies claims, answers questions and writes notes (default sonnet)
  --gate-model <model>   model that picks out claims and writes recaps (default haiku)
  --threshold <0-1>      minimum check-worthiness to verify a claim (default 0.5)
  --parallel <n>         claims verified at once (default 2)
  --budget <usd>         stop checking once a session has cost this much (default 3)
  --context <file>       background notes for this session (agenda, résumé, film title...)
  --terms <file>         words the recognizer gets wrong: "term" or "wrong -> right" per line
  --engine <name>        speech (default) or dictation (older model; uses --terms as hints)
  --title <name>         session name used in the log file name
  --retain-days <n>      on start, delete sessions older than n days
  --mic <name|uid>       microphone to use instead of the default (`consig devices`)
  --app <bundle-id>      capture only this app's sound, repeatable (instead of all system audio)
  --no-mic               do not capture the microphone
  --no-system            do not capture system audio
  --aec                  voice processing (echo cancellation) on the mic
  --notify               macOS notification when a claim is found false or misleading
  --no-check             transcribe only, do not ask Claude

while listening, type a line and press Enter:
  ? <question>           ask about the last 5 minutes (searches the web if needed)
  recap [minutes]        recap the last few minutes (default 5)
  wrong <id> / right <id>  mark a finding, kept in the session log
  cost                   money spent so far this session
  forget                 delete this session's log now and stop saving it
"""

struct Config {
    var command = ""
    var positional: [String] = []
    var locale = Locale(identifier: "ja_JP")
    var themLocale: Locale?
    var factcheck = FactcheckOptions()
    var vocabulary = Vocabulary()
    var engine = SpeechEngine.speech
    var title: String?
    var mic = true
    var system = true
    var micDevice: String?
    var apps: [String] = []
    var echoCancel = false
    var check = true
    var notify = false
    var json = false
    var stereo = false
    var retainDays: Double?
    var days: Double?

    init(_ args: [String]) throws {
        var it = args.makeIterator()
        func value(_ flag: String) throws -> String {
            guard let v = it.next() else { throw ConsigError("\(flag) needs a value") }
            return v
        }
        func number(_ flag: String) throws -> Double {
            guard let n = Double(try value(flag)), n.isFinite, n >= 0, n <= 1_000_000 else {
                throw ConsigError("\(flag) needs a number")
            }
            return n
        }
        while let arg = it.next() {
            switch arg {
            case "--lang": locale = Locale(identifier: try value(arg))
            case "--lang-them": themLocale = Locale(identifier: try value(arg))
            case "--reply": factcheck.replyLanguage = try value(arg)
            case "--model": factcheck.verifyModel = try value(arg)
            case "--gate-model": factcheck.gateModel = try value(arg)
            case "--threshold": factcheck.threshold = min(1, try number(arg))
            case "--parallel": factcheck.parallel = min(16, max(1, Int(try number(arg))))
            case "--budget": factcheck.budgetUSD = try number(arg)
            case "--context":
                let path = try value(arg)
                factcheck.context = try String(contentsOfFile: path, encoding: .utf8)
            case "--terms":
                vocabulary = try Vocabulary(file: try value(arg))
                factcheck.terms = vocabulary.terms
            case "--engine":
                let name = try value(arg)
                guard let chosen = SpeechEngine(rawValue: name) else { throw ConsigError("--engine is speech or dictation") }
                engine = chosen
            case "--title": title = try value(arg)
            case "--retain-days": retainDays = try number(arg)
            case "--days": days = try number(arg)
            case "--mic": micDevice = try value(arg)
            case "--app": apps.append(try value(arg))
            case "--no-mic": mic = false
            case "--no-system": system = false
            case "--aec": echoCancel = true
            case "--notify": notify = true
            case "--no-check": check = false
            case "--json": json = true
            case "--stereo": stereo = true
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
        // A claude child that died must not take us down when we write to its stdin.
        signal(SIGPIPE, SIG_IGN)
        do {
            let config = try Config(Array(CommandLine.arguments.dropFirst()))
            if ["listen", "watch", "permissions"].contains(config.command) {
                Responsibility.disclaimIfNeeded()
            }
            switch config.command {
            case "listen": try await listen(config)
            case "watch": try await watch(config)
            case "file": try await file(config)
            case "replay": try await replay(config)
            case "notes": try await Notes.run(config)
            case "eval": try await Evaluation.run(config)
            case "permissions": await permissions()
            case "devices": devices()
            case "sessions": try History.sessions()
            case "show":
                if config.json { try History.showJSON(config.positional.first ?? "last") }
                else { try History.show(config.positional.first ?? "last") }
            case "search": try History.search(config.positional.joined(separator: " "))
            case "export": try History.export(config.positional.first ?? "last")
            case "prune":
                guard let days = config.days else { throw ConsigError("prune needs --days <n>") }
                try History.prune(olderThanDays: days)
            case "consent": print(History.consentNotice)
            case "mcp": Mcp.run()
            default:
                if config.command == "help" {
                    print(usage)
                } else {
                    try? FileHandle.standardError.write(contentsOf: Data((usage + "\n").utf8))
                    exit(2)
                }
            }
        } catch let error as ConsigError {
            log("error: \(error)")
            exit(1)
        } catch {
            log("error: \(error.localizedDescription)")
            exit(1)
        }
    }

    // MARK: - commands

    static func listen(_ config: Config) async throws {
        guard config.mic || config.system else { throw ConsigError("nothing to listen to") }
        if let days = config.retainDays { try History.prune(olderThanDays: days) }
        try await ensurePermissions(config)
        Stop.install()
        try await capture(config, title: config.title ?? "session") {
            await Stop.wait()
            log("stopping... (Ctrl-C again to quit now)")
        }
    }

    static func watch(_ config: Config) async throws {
        guard config.mic || config.system else { throw ConsigError("nothing to listen to") }
        try await ensurePermissions(config)
        Stop.install()
        let apps = Set(config.apps.isEmpty ? CallDetector.defaultApps : config.apps)
        var config = config
        config.apps = []  // --app picks the call apps to watch; capture all system audio
        log("watching for calls (Ctrl-C to stop)...")
        while !Stop.requested {
            if let days = config.retainDays { try History.prune(olderThanDays: days) }
            guard let app = await CallDetector.waitForCall(apps: apps) else { break }
            let name = app.split(separator: ".").last.map(String.init) ?? app
            log("call detected (\(app)), listening until it ends")
            try await capture(config, title: config.title ?? "call-\(name)") {
                await CallDetector.waitForEnd(apps: apps)
                log(Stop.requested ? "stopping... (Ctrl-C again to quit now)" : "call ended")
            }
        }
    }

    private static func ensurePermissions(_ config: Config) async throws {
        if config.mic { try await Permissions.ensureMicrophone() }
        if config.system { try await Permissions.ensureSystemAudio() }
    }

    /// One live session: capture until `until` returns, then save.
    private static func capture(_ config: Config, title: String, until: () async -> Void) async throws {
        let session = try await Session(config: config, title: title)
        var mic: MicCapture?
        var system: SystemAudioCapture?
        do {
            if config.mic {
                let transcriber = try await session.addTranscriber(.me)
                let capture = MicCapture()
                try await MainActor.run {
                    try capture.start(echoCancel: config.echoCancel, device: config.micDevice) {
                        transcriber.feed($0, hostTime: $1)
                    }
                }
                mic = capture
            }
            if config.system {
                let transcriber = try await session.addTranscriber(.them)
                let capture = SystemAudioCapture(apps: config.apps)
                try capture.start { transcriber.feed($0, hostTime: $1) }
                system = capture
            }
        } catch {
            if let mic { await MainActor.run { mic.stop() } }
            system?.stop()
            await session.finish()
            throw error
        }
        log(config.check
            ? "listening (\(config.locale.identifier)). Type ? <question> / recap / cost / forget, Ctrl-C to stop."
            : "listening (\(config.locale.identifier)), transcribing only. Ctrl-C to stop.")
        log("recording? tell the other side; `consig consent` prints a notice.")
        let commands = Task { await session.readCommands() }

        await until()
        commands.cancel()
        if let mic { await MainActor.run { mic.stop() } }
        system?.stop()
        await session.finish()
    }

    static func file(_ config: Config) async throws {
        guard let path = config.positional.first else { throw ConsigError("file needs an audio path") }
        let audio: AVAudioFile
        do {
            audio = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        } catch {
            throw ConsigError("cannot read \(path) as audio (\(FileManager.default.fileExists(atPath: path) ? "unsupported format" : "no such file"))")
        }
        let format = audio.processingFormat
        if config.stereo, format.channelCount != 2 {
            throw ConsigError("--stereo needs a two-channel recording (left = you, right = them)")
        }
        Stop.install()
        let title = config.title ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        var config = config
        config.factcheck.offline = true
        let session = try await Session(config: config, title: title)
        let transcribers: [LiveTranscriber]
        do {
            transcribers = config.stereo
                ? [try await session.addTranscriber(.me), try await session.addTranscriber(.them)]
                : [try await session.addTranscriber(.them)]
        } catch {
            session.discard()
            throw error
        }
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1) else {
            throw ConsigError("unsupported audio format")
        }
        while audio.framePosition < audio.length, !Stop.requested {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else { break }
            do {
                try audio.read(into: buffer)
            } catch {
                // A truncated recording: keep what was read.
                log("stopped reading \(path) at frame \(audio.framePosition) of \(audio.length): \(error.localizedDescription)")
                break
            }
            if buffer.frameLength == 0 { break }
            if config.stereo {
                for (channel, transcriber) in transcribers.enumerated() {
                    if let one = Self.channel(channel, of: buffer, as: mono) { transcriber.feed(one) }
                }
            } else {
                transcribers[0].feed(buffer)
            }
            for transcriber in transcribers { await transcriber.waitForRoom() }
        }
        if Stop.requested { log("stopping... (Ctrl-C again to quit now)") }
        await session.finish()
    }

    private static func channel(_ index: Int, of buffer: AVAudioPCMBuffer, as mono: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let source = buffer.floatChannelData, index < Int(buffer.format.channelCount),
              let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
              let target = out.floatChannelData else { return nil }
        out.frameLength = buffer.frameLength
        target[0].update(from: source[index], count: Int(buffer.frameLength))
        return out
    }

    static func replay(_ config: Config) async throws {
        guard let key = config.positional.first else { throw ConsigError("replay needs a session") }
        let source = try SessionLog.find(key)
        let utterances = try SessionLog.read(source).compactMap { entry -> Utterance? in
            guard entry.kind == .utterance, let speaker = entry.speaker else { return nil }
            return Utterance(at: entry.at, speaker: speaker, text: entry.text)
        }
        Stop.install()
        let title = config.title ?? "replay-" + source.deletingPathExtension().lastPathComponent
        var config = config
        config.factcheck.offline = true
        let session = try await Session(config: config, title: title)
        // Original times: they keep the spoken order, and offline mode drops nothing as stale.
        for utterance in utterances where !Stop.requested { session.heard(utterance) }
        await session.finish()
    }

    static func permissions() async {
        try? await Permissions.ensureMicrophone()
        try? await Permissions.ensureSystemAudio()
        Permissions.report()
    }

    static func devices() {
        let inputs = AudioDevices.inputs()
        if inputs.isEmpty { return print("no microphones found") }
        for input in inputs {
            let bluetooth = AudioDevices.isBluetooth(input.id) ? "  (Bluetooth)" : ""
            print("\(input.isDefault ? "*" : " ") \(Terminal.clean(input.name))  [\(Terminal.clean(input.uid))]\(bluetooth)")
        }
    }
}

/// One run: transcribers -> terminal + session log + fact-checker.
final class Session: @unchecked Sendable {
    let config: Config
    let log: SessionLog
    private let checker: Factchecker?
    private var transcribers: [LiveTranscriber] = []
    private let utterances: AsyncStream<Utterance>
    private let utteranceSink: AsyncStream<Utterance>.Continuation
    private var forwarder: Task<Void, Never>?

    /// Echo suppression on speakers: mic lines wait briefly so a matching system
    /// line can still cancel them.
    private let echoLock = NSLock()
    private var heldMine: [(id: UUID, utterance: Utterance)] = []
    private var recentTheirs: [Utterance] = []
    private var finished = false

    init(config: Config, title: String) async throws {
        self.config = config
        let log = try SessionLog(title: title)
        self.log = log
        (utterances, utteranceSink) = AsyncStream<Utterance>.makeStream()
        if config.check {
            do {
                try ClaudeCall.preflight()
            } catch {
                log.discard()
                throw error
            }
            let notify = config.notify
            checker = Factchecker(options: config.factcheck, events: .init(
                claim: { claim in
                    Terminal.claim(claim)
                    log.write(.init(at: claim.at, kind: .claim, text: claim.text, speaker: claim.speaker,
                                    claimID: claim.id, score: claim.score))
                },
                repeatClaim: { claim, earlier, finding in
                    Terminal.repeated(claim, earlier: earlier, finding: finding)
                    log.write(.init(at: claim.at, kind: .repeatClaim, text: claim.text, speaker: claim.speaker,
                                    claimID: earlier.id, verdict: finding?.verdict))
                },
                finding: { claim, finding in
                    Terminal.finding(claim, finding)
                    log.write(.init(at: Date(), kind: .finding, text: finding.summary, claimID: claim.id,
                                    verdict: finding.verdict, correction: finding.correction,
                                    sources: finding.sources, costUSD: finding.costUSD))
                    if notify, !finding.failed, [.false, .misleading].contains(finding.verdict) {
                        Notifier.post(title: "\(finding.verdict.mark) \(claim.text)",
                                      body: finding.correction.isEmpty ? finding.summary : finding.correction)
                    }
                },
                activity: { id, text in Terminal.activity(id, text) },
                dropped: { claim, reason in
                    Terminal.dropped(claim, reason: reason)
                    log.write(.init(at: Date(), kind: .dropped, text: reason, claimID: claim.id))
                },
                notice: { consig.log($0) }))
        } else {
            checker = nil
        }
        // A single consumer keeps utterances in the order they were heard.
        let checker = self.checker
        let stream = utterances
        forwarder = Task {
            for await utterance in stream { await checker?.add(utterance) }
        }
    }

    func addTranscriber(_ speaker: Speaker) async throws -> LiveTranscriber {
        let locale = speaker == .them ? (config.themLocale ?? config.locale) : config.locale
        let transcriber = try await LiveTranscriber(speaker: speaker, locale: locale,
                                                    partials: Terminal.showsPartials && !config.factcheck.offline,
                                                    engine: config.engine, contextualStrings: config.vocabulary.terms)
        try await transcriber.start(onFinal: { [weak self] text, spokenAt in
            self?.heard(Utterance(at: spokenAt, speaker: speaker, text: text))
        }, onPartial: { text in
            Terminal.partial(speaker, text)
        })
        transcribers.append(transcriber)
        return transcriber
    }

    /// A session that could not start: leave no empty log behind.
    func discard() { log.discard() }

    func heard(_ raw: Utterance) {
        let text = config.vocabulary.apply(raw.text)
        let utterance = Utterance(at: raw.at, speaker: raw.speaker, text: text)
        guard echoCanBeHeard else { return deliver(utterance) }

        echoLock.lock()
        let cutoff = Date().addingTimeInterval(-10)
        recentTheirs.removeAll { $0.at < cutoff }
        if utterance.speaker == .them {
            recentTheirs.append(utterance)
            let echoes = heldMine.filter { EchoFilter.isEcho($0.utterance, of: utterance) }
            heldMine.removeAll { held in echoes.contains { $0.id == held.id } }
            echoLock.unlock()
            for echo in echoes { dropEcho(echo.utterance) }
            return deliver(utterance)
        }
        if recentTheirs.contains(where: { EchoFilter.isEcho(utterance, of: $0) }) {
            echoLock.unlock()
            return dropEcho(utterance)
        }
        let id = UUID()
        heldMine.append((id, utterance))
        echoLock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + EchoFilter.window) { [weak self] in
            self?.release(id)
        }
    }

    /// Only on the built-in speakers, with both sources and no voice processing,
    /// does the mic pick up the other side.
    private var echoCanBeHeard: Bool {
        config.mic && config.system && !config.echoCancel && !config.factcheck.offline && Route.outputIsSpeakers()
    }

    private func release(_ id: UUID) {
        echoLock.lock()
        guard let index = heldMine.firstIndex(where: { $0.id == id }) else { return echoLock.unlock() }
        let held = heldMine.remove(at: index).utterance
        echoLock.unlock()
        deliver(held)
    }

    private func dropEcho(_ utterance: Utterance) {
        if Debug.enabled { consig.log("dropped echo: \(utterance.text)") }
    }

    private func deliver(_ utterance: Utterance) {
        echoLock.lock()
        let closed = finished
        echoLock.unlock()
        guard !closed else { return }
        Terminal.utterance(utterance)
        log.record(utterance)
        utteranceSink.yield(utterance)
    }

    func readCommands() async {
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                await command(line.trimmingCharacters(in: .whitespaces))
            }
        } catch {}
    }

    private func command(_ line: String) async {
        guard !line.isEmpty else { return }
        let words = line.split(separator: " ", maxSplits: 1).map(String.init)
        if words[0].lowercased() == "forget" {
            log.discard()
            return Terminal.plain("\(Terminal.dim)this session's log was deleted; nothing more is saved\(Terminal.reset)")
        }
        guard let checker else { return Terminal.plain("commands: forget (fact-checking is off)") }
        switch words[0].lowercased() {
        case "?", "ask":
            guard words.count > 1 else { return Terminal.plain("usage: ? <question>") }
            await ask(words[1], checker: checker)
        case _ where line.hasPrefix("?"):
            await ask(String(line.dropFirst()).trimmingCharacters(in: .whitespaces), checker: checker)
        case "recap":
            let asked = words.count > 1 ? Double(words[1]) ?? 5 : 5
            let minutes = asked.isFinite ? min(240, max(1, asked)) : 5
            guard let cap = await checker.reserve(0.1) else { return Terminal.plain("budget used up (--budget)") }
            let transcript = await checker.recent(seconds: minutes * 60)
            Terminal.plain("\(Terminal.dim)recapping the last \(Int(minutes)) min...\(Terminal.reset)")
            let (text, cost) = await Assistant.recap(transcript: transcript, options: config.factcheck, cap: cap)
            await checker.settle(reserved: cap, spent: cost)
            Terminal.answer("recap", text)
            log.write(.init(at: Date(), kind: .recap, text: text, costUSD: cost))
        case "wrong", "right":
            guard words.count > 1, let id = Int(words[1].trimmingCharacters(in: CharacterSet(charactersIn: "#"))),
                  await checker.claim(id) != nil
            else { return Terminal.plain("usage: \(words[0]) <finding id>") }
            log.write(.init(at: Date(), kind: .feedback, text: words[0].lowercased(), claimID: id))
            Terminal.plain("\(Terminal.dim)#\(id) marked \(words[0].lowercased())\(Terminal.reset)")
        case "cost":
            let spent = await checker.spentUSD
            Terminal.plain(String(format: "spent $%.3f of $%.2f", spent, config.factcheck.budgetUSD))
        default:
            Terminal.plain("commands: ? <question> · recap [min] · wrong <id> · right <id> · cost · forget")
        }
    }

    private func ask(_ question: String, checker: Factchecker) async {
        guard let cap = await checker.reserve(Verifier.maxCostPerClaim) else {
            return Terminal.plain("budget used up (--budget)")
        }
        let transcript = await checker.recent(seconds: 300)
        log.write(.init(at: Date(), kind: .ask, text: question))
        Terminal.plain("\(Terminal.dim)asking: \(question)\(Terminal.reset)")
        let (answer, cost) = await Assistant.ask(question, transcript: transcript, options: config.factcheck, cap: cap)
        await checker.settle(reserved: cap, spent: cost)
        Terminal.answer("answer", answer)
        log.write(.init(at: Date(), kind: .answer, text: answer, costUSD: cost))
    }

    func finish() async {
        for transcriber in transcribers { await transcriber.finish() }
        // Mic lines still held for echo checking are real speech: keep them.
        let held = echoLock.withLock {
            defer { heldMine.removeAll() }
            return heldMine.map(\.utterance)
        }
        for utterance in held { deliver(utterance) }
        echoLock.withLock { finished = true }
        Terminal.clearPartial()
        utteranceSink.finish()
        await forwarder?.value
        if let checker {
            if await !checker.idle() { consig.log("waiting for the last checks... (Ctrl-C again to skip)") }
            let deadline = Date().addingTimeInterval(config.factcheck.offline ? 3600 : 180)
            while await !checker.idle(), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(250))
            }
            // Anything still running past the deadline would finish unseen; stop it.
            ChildProcesses.terminateAll()
            let spent = await checker.spentUSD
            log.write(.init(at: Date(), kind: .cost, text: "session total", costUSD: spent))
            consig.log(String(format: "cost $%.3f", spent))
        }
        let keep = log.heardAnything
        log.close()
        if keep {
            consig.log("saved \(log.url.path)")
        } else {
            log.discard()
            consig.log("nothing was heard; no session saved")
        }
    }
}

/// --notify: a macOS notification for a wrong or misleading claim. The text
/// goes in as an argument, never into the script, so it cannot inject AppleScript.
enum Notifier {
    static func post(title: String, body: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)",
            "-e", "end run", "--", String(Terminal.clean(title).prefix(120)), String(Terminal.clean(body).prefix(240)),
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}
