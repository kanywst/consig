import Foundation

/// One headless `claude -p` call. Every call is stateless: no session grows
/// over a long call, and each claim is checked with only its own text.
struct ClaudeCall {
    var model: String
    var systemPrompt: String
    var prompt: String
    var tools: [String] = []
    var schema: String?
    var maxBudgetUSD: Double?
    var timeout: TimeInterval = 120
    var claude = "claude"

    struct Result {
        var text: String
        var structured: [String: Any]?
        /// Every URL that a tool actually returned or fetched during the call.
        var groundedURLs: Set<String>
        var costUSD: Double
        var isError: Bool
    }

    /// Working directory for the child, so no project CLAUDE.md is picked up.
    private static let workdir: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("consigliere-claude")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    func run(onActivity: (@Sendable (String) -> Void)? = nil) async throws -> Result {
        var arguments = [
            claude, "-p",
            "--output-format", "stream-json",
            "--verbose",
            "--model", model,
            "--system-prompt", systemPrompt,
            "--tools", tools.joined(separator: ","),
            "--no-session-persistence",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--setting-sources", "",
        ]
        if !tools.isEmpty { arguments += ["--allowedTools", tools.joined(separator: ",")] }
        if let schema { arguments += ["--json-schema", schema] }
        if let maxBudgetUSD { arguments += ["--max-budget-usd", String(format: "%.2f", maxBudgetUSD)] }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.currentDirectoryURL = Self.workdir
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data(prompt.utf8))
        try stdin.fileHandleForWriting.close()

        let watchdog = Task {
            try await Task.sleep(for: .seconds(timeout))
            if process.isRunning { process.terminate() }
        }
        defer { watchdog.cancel() }

        // Drain stderr concurrently so a chatty child never blocks on a full pipe.
        let errors = Task.detached { () -> String in
            let data = (try? stderr.fileHandleForReading.readToEnd()) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }

        var result = Result(text: "", structured: nil, groundedURLs: [], costUSD: 0, isError: true)
        for try await line in stdout.fileHandleForReading.bytes.lines {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            Self.collect(event, into: &result, onActivity: onActivity)
        }
        process.waitUntilExit()
        let stderrText = await errors.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isError, !stderrText.isEmpty { log("claude: \(stderrText.prefix(300))") }
        return result
    }

    private static func collect(_ event: [String: Any], into result: inout Result,
                                onActivity: (@Sendable (String) -> Void)?) {
        switch event["type"] as? String {
        case "assistant":
            let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for block in content where block["type"] as? String == "tool_use" {
                let input = block["input"] as? [String: Any] ?? [:]
                if let url = input["url"] as? String { result.groundedURLs.insert(normalize(url)) }
                let detail = (input["query"] ?? input["url"]).map { "\($0)" } ?? ""
                onActivity?("\(block["name"] as? String ?? "tool") \(detail)")
            }
        case "user":
            // WebSearch puts its hits in tool_use_result.results[].content[].url.
            if let toolResult = event["tool_use_result"] as? [String: Any],
               let results = toolResult["results"] as? [Any] {
                for case let entry as [String: Any] in results {
                    for case let hit as [String: Any] in entry["content"] as? [Any] ?? [] {
                        if let url = hit["url"] as? String { result.groundedURLs.insert(normalize(url)) }
                    }
                }
            }
        case "result":
            result.isError = event["is_error"] as? Bool ?? false
            result.text = event["result"] as? String ?? ""
            result.structured = event["structured_output"] as? [String: Any]
            result.costUSD = event["total_cost_usd"] as? Double ?? 0
        default:
            break
        }
    }

    /// Compares URLs loosely: scheme, trailing slash and fragment do not count.
    static func normalize(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = s.firstIndex(of: "#") { s = String(s[..<hash]) }
        for prefix in ["https://", "http://"] where s.hasPrefix(prefix) { s.removeFirst(prefix.count) }
        if s.hasPrefix("www.") { s.removeFirst(4) }
        while s.hasSuffix("/") { s.removeLast() }
        return s.removingPercentEncoding?.lowercased() ?? s.lowercased()
    }
}
