import Foundation

/// Keeps one headless Claude Code session open and feeds it the transcript in
/// small batches. Each batch is one turn; Claude researches the claims in it
/// (WebSearch / WebFetch) and answers with short verdicts.
final class Advisor {
    struct Options {
        var model = "sonnet"
        var replyLanguage = "Japanese"
        var context: String?
        var batchSeconds: TimeInterval = 6
        var claude = "claude"
    }

    private let options: Options
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let queue = DispatchQueue(label: "consigliere.advisor")
    private var timer: DispatchSourceTimer?
    private var pending: [Utterance] = []
    private var busy = false
    private var lineBuffer = Data()

    var onAdvice: ((String) -> Void)?
    var onActivity: ((String) -> Void)?

    init(options: Options) {
        self.options = options
    }

    func start() throws {
        let tools = "WebSearch,WebFetch"
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            options.claude, "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--model", options.model,
            "--tools", tools,
            "--allowedTools", tools,
            "--append-system-prompt", systemPrompt(),
            "--no-session-persistence",
            "--strict-mcp-config",
            "--disable-slash-commands",
        ]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.queue.async { self?.consume(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
                log("claude: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        process.terminationHandler = { [weak self] process in
            self?.queue.async { self?.busy = false }
            if process.terminationReason != .exit || process.terminationStatus != 0 {
                log("claude exited (status \(process.terminationStatus)); no more verdicts this session")
            }
        }
        try process.run()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.flushIfDue(force: false) }
        timer.resume()
        self.timer = timer
    }

    func submit(_ utterance: Utterance) {
        queue.async { self.pending.append(utterance) }
    }

    /// Sends whatever is pending and waits until Claude has answered everything.
    func drain(timeout: TimeInterval = 180) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let done: Bool = queue.sync {
                flushIfDue(force: true)
                return !busy && pending.isEmpty
            }
            if done { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
        log("gave up waiting for claude after \(Int(timeout))s")
    }

    func stop() {
        timer?.cancel()
        try? stdin.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    // MARK: - queue-confined

    private func flushIfDue(force: Bool) {
        guard !busy, let first = pending.first else { return }
        let chars = pending.reduce(0) { $0 + $1.text.count }
        guard force || chars >= 240 || Date().timeIntervalSince(first.at) >= options.batchSeconds else { return }
        let lines = pending.map { "[\($0.speaker.label)] \($0.text)" }.joined(separator: "\n")
        pending.removeAll()
        send("New transcript lines:\n\(lines)")
    }

    private func send(_ text: String) {
        let message: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": text],
        ]
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        busy = true
        do {
            try stdin.fileHandleForWriting.write(contentsOf: data)
        } catch {
            busy = false
            log("could not write to claude: \(error)")
        }
    }

    private func consume(_ data: Data) {
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer[lineBuffer.startIndex..<newline]
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            guard !line.isEmpty,
                  let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            else { continue }
            handle(event)
        }
    }

    private func handle(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "assistant":
            let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for block in content where block["type"] as? String == "tool_use" {
                let input = block["input"] as? [String: Any] ?? [:]
                let detail = (input["query"] ?? input["url"]).map { "\($0)" } ?? ""
                onActivity?("\(block["name"] as? String ?? "tool") \(detail)")
            }
        case "result":
            busy = false
            if let result = event["result"] as? String {
                let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, trimmed != "-" { onAdvice?(trimmed) }
            } else if event["is_error"] as? Bool == true {
                log("claude turn failed: \(event["subtype"] ?? "unknown")")
            }
        default:
            break
        }
    }

    private func systemPrompt() -> String {
        var prompt = """
        You are consigliere: the user's advisor, listening live to a phone call, meeting, interview or video.
        Each user message holds new lines of a speech-to-text transcript. [自分] is the user, [相手] is the other side \
        (or the video's audio). Expect recognition errors; read through them.

        For every batch:
        1. Pick out claims worth checking: numbers, dates, history, names, technical facts, laws and rules, quotes, \
        promises that can be verified.
        2. Verify them with WebSearch / WebFetch when you are not certain.
        3. Answer only with verdicts, at most 3 lines, one claim per line:
           ✓ <claim> — <why, briefly> <source URL>
           ✗ <claim> — <what is actually true> <source URL>
           △ <claim> — <what is misleading or partly wrong>
           ? <claim> — <could not confirm>
           Optionally one more line starting with "→ " for a question the user should ask back, or a correction to \
        something the user said.
        If nothing in the batch is worth checking, answer with a single "-".
        No greetings, no preamble, no restating the transcript. Write in \(options.replyLanguage).
        """
        if let context = options.context, !context.isEmpty {
            prompt += "\n\nBackground the user gave you for this session:\n\(context)"
        }
        return prompt
    }
}
