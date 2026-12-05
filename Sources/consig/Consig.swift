import AVFoundation
import Foundation

let usage = """
usage:
  consig listen [options]          listen to the mic (you) and system audio (them) live
  consig file <audio> [options]    transcribe and check a recording (speaker: them)
  consig replay <session>          run the fact-check again on a saved session's transcript
  consig eval [file]               score the verifier on labelled claims (default eval/claims.jsonl)
  consig permissions               show and request microphone / system audio access
  consig sessions                  list saved sessions
  consig show [last|<name>]        print a session's transcript and findings
  consig search <text>             search every saved session
  consig export [last|<name>]      print a session as Markdown
  consig prune --days <n>          delete sessions older than n days
  consig consent                   print a recording notice to read or paste to the other side

options:
  --lang <locale>        speech locale (default ja_JP)
  --reply <language>     language for findings (default Japanese)
  --model <model>        model that verifies claims and answers questions (default sonnet)
  --gate-model <model>   model that picks out claims (default haiku)
  --threshold <0-1>      minimum check-worthiness to verify a claim (default 0.5)
  --parallel <n>         claims verified at once (default 2)
  --budget <usd>         stop checking once a session has cost this much (default 3)
  --context <file>       background notes for this session (agenda, résumé, film title...)
  --title <name>         session name used in the log file name
  --retain-days <n>      on start, delete sessions older than n days
  --no-mic               do not capture the microphone
  --no-system            do not capture system audio
  --aec                  voice processing (echo cancellation) on the mic
  --no-check             transcribe only, do not ask Claude

while listening, type a line and press Enter:
  ? <question>           ask about the last 5 minutes (searches the web if needed)
  recap [minutes]        recap the last few minutes (default 5)
  wrong <id> / right <id>  mark a finding, kept in the session log
  cost                   money spent so far this session
"""

struct Config {
    var command = ""
    var positional: [String] = []
    var locale = Locale(identifier: "ja_JP")
    var factcheck = FactcheckOptions()
    var title: String?
    var mic = true
    var system = true
    var echoCancel = false
    var check = true
    var retainDays: Int?
    var days: Int?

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
            case "--reply": factcheck.replyLanguage = try value(arg)
            case "--model": factcheck.verifyModel = try value(arg)
            case "--gate-model": factcheck.gateModel = try value(arg)
            case "--threshold": factcheck.threshold = min(1, try number(arg))
            case "--parallel": factcheck.parallel = min(16, max(1, Int(try number(arg))))
            case "--budget": factcheck.budgetUSD = try number(arg)
            case "--context":
                let path = try value(arg)
                factcheck.context = try String(contentsOfFile: path, encoding: .utf8)
            case "--title": title = try value(arg)
            case "--retain-days": retainDays = Int(try number(arg))
            case "--days": days = Int(try number(arg))
            case "--no-mic": mic = false
            case "--no-system": system = false
            case "--aec": echoCancel = true
            case "--no-check": check = false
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
            if ["listen", "permissions"].contains(config.command) {
                Responsibility.disclaimIfNeeded()
            }
            switch config.command {
            case "listen": try await listen(config)
            case "file": try await file(config)
            case "replay": try await replay(config)
            case "eval": try await Evaluation.run(config)
            case "permissions": await permissions()
            case "sessions": try History.sessions()
            case "show": try History.show(config.positional.first ?? "last")
            case "search": try History.search(config.positional.joined(separator: " "))
            case "export": try History.export(config.positional.first ?? "last")
            case "prune":
                guard let days = config.days else { throw ConsigError("prune needs --days <n>") }
                try History.prune(olderThanDays: days)
            case "consent": print(History.consentNotice)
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
        if let days = config.retainDays { try History.prune(olderThanDays: days) }
        if config.mic { try await Permissions.ensureMicrophone() }
        if config.system { try await Permissions.ensureSystemAudio() }

        let session = try await Session(config: config, title: config.title ?? "session")
        var mic: MicCapture?
        var system: SystemAudioCapture?
        do {
            if config.mic {
                let transcriber = try await session.addTranscriber(.me)
                let capture = MicCapture()
                try capture.start(echoCancel: config.echoCancel) { transcriber.feed($0) }
                mic = capture
            }
            if config.system {
                let transcriber = try await session.addTranscriber(.them)
                let capture = SystemAudioCapture()
                try capture.start { transcriber.feed($0) }
                system = capture
            }
        } catch {
            mic?.stop()
            system?.stop()
            await session.finish()
            throw error
        }
        log("listening (\(config.locale.identifier)). Type ? <question> / recap / cost, Ctrl-C to stop.")
        log("recording? tell the other side; `consig consent` prints a notice.")
        let commands = Task { await session.readCommands() }

        await waitForInterrupt()
        log("stopping... (Ctrl-C again to quit now)")
        commands.cancel()
        mic?.stop()
        system?.stop()
        await session.finish()
    }

    static func file(_ config: Config) async throws {
        guard let path = config.positional.first else { throw ConsigError("file needs an audio path") }
        let audio = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let title = config.title ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        var config = config
        config.factcheck.offline = true
        let session = try await Session(config: config, title: title)
        let transcriber = try await session.addTranscriber(.them)
        let format = audio.processingFormat
        while audio.framePosition < audio.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else { break }
            try audio.read(into: buffer)
            if buffer.frameLength == 0 { break }
            transcriber.feed(buffer)
        }
        await session.finish()
    }

    static func replay(_ config: Config) async throws {
        guard let key = config.positional.first else { throw ConsigError("replay needs a session") }
        let source = try SessionLog.find(key)
        let utterances = try SessionLog.read(source).compactMap { entry -> Utterance? in
            guard entry.kind == .utterance, let speaker = entry.speaker else { return nil }
            return Utterance(at: entry.at, speaker: speaker, text: entry.text)
        }
        let title = config.title ?? "replay-" + source.deletingPathExtension().lastPathComponent
        var config = config
        config.factcheck.offline = true
        let session = try await Session(config: config, title: title)
        for utterance in utterances {
            // Re-stamp with now so the stale-claim cutoff measures processing time.
            session.heard(Utterance(at: Date(), speaker: utterance.speaker, text: utterance.text))
        }
        await session.finish()
    }

    static func permissions() async {
        try? await Permissions.ensureMicrophone()
        try? await Permissions.ensureSystemAudio()
        Permissions.report()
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
                    guard !resumed else { exit(130) }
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

/// One run: transcribers -> terminal + session log + fact-checker.
final class Session: @unchecked Sendable {
    let config: Config
    let log: SessionLog
    private let checker: Factchecker?
    private var transcribers: [LiveTranscriber] = []
    private let utterances: AsyncStream<Utterance>
    private let utteranceSink: AsyncStream<Utterance>.Continuation
    private var forwarder: Task<Void, Never>?

    init(config: Config, title: String) async throws {
        self.config = config
        let log = try SessionLog(title: title)
        self.log = log
        (utterances, utteranceSink) = AsyncStream<Utterance>.makeStream()
        if config.check {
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
        let transcriber = try await LiveTranscriber(speaker: speaker, locale: config.locale)
        try await transcriber.start { [weak self] text, spokenAt in
            self?.heard(Utterance(at: spokenAt, speaker: speaker, text: text))
        }
        transcribers.append(transcriber)
        return transcriber
    }

    func heard(_ utterance: Utterance) {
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
        guard !line.isEmpty, let checker else { return }
        let words = line.split(separator: " ", maxSplits: 1).map(String.init)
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
            Terminal.plain("commands: ? <question> · recap [min] · wrong <id> · right <id> · cost")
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
        utteranceSink.finish()
        await forwarder?.value
        if let checker {
            if await !checker.idle() { consig.log("waiting for the last checks... (Ctrl-C again to skip)") }
            let deadline = Date().addingTimeInterval(config.factcheck.offline ? 3600 : 180)
            while await !checker.idle(), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(250))
            }
            let spent = await checker.spentUSD
            log.write(.init(at: Date(), kind: .cost, text: "session total", costUSD: spent))
            consig.log(String(format: "cost $%.3f", spent))
        }
        log.close()
        consig.log("saved \(log.url.path)")
    }
}
