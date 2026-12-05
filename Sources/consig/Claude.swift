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
        var text = ""
        var structured: [String: Any]?
        /// URLs that a search returned or a fetch actually retrieved during the call.
        var groundedURLs: Set<String> = []
        var costUSD = 0.0
        var isError = true
        /// False when the call died before reporting (killed, crashed, not found).
        var reported = false
    }

    /// Working directory for the child, so no project CLAUDE.md is picked up.
    private static let workdir: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("consigliere-claude")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Never blocks a cooperative thread: termination, stderr and stdin are all
    /// handled off the Swift concurrency pool, so many calls can run at once.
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

        let (exited, exit) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in exit.yield(); exit.finish() }

        let errors = StderrCollector()
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { errors.append(data) }
        }

        try process.run()
        let watchdog = Task {
            try await Task.sleep(for: .seconds(timeout))
            if process.isRunning { process.terminate() }
        }
        defer { watchdog.cancel() }

        let input = Data(prompt.utf8)
        DispatchQueue.global().async {
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }

        var result = Result()
        var pendingFetches: [String: String] = [:]  // tool_use id -> requested URL
        // Split on LF only: bytes.lines also breaks on U+2028, U+2029 and U+0085,
        // which JSON.stringify leaves unescaped inside strings (page titles...).
        var line = Data()
        for try await byte in stdout.fileHandleForReading.bytes {
            if byte == 0x0A {
                Self.collect(line, into: &result, fetches: &pendingFetches, onActivity: onActivity)
                line.removeAll(keepingCapacity: true)
            } else {
                line.append(byte)
            }
        }
        if !line.isEmpty { Self.collect(line, into: &result, fetches: &pendingFetches, onActivity: onActivity) }
        for await _ in exited {}

        if result.isError {
            let text = errors.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { log("claude: \(text.prefix(300))") }
        }
        // A call that never reported may still have spent up to its cap.
        if !result.reported { result.costUSD = maxBudgetUSD ?? 0 }
        return result
    }

    private static func collect(_ line: Data, into result: inout Result, fetches: inout [String: String],
                                onActivity: (@Sendable (String) -> Void)?) {
        guard !line.isEmpty, let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        switch event["type"] as? String {
        case "assistant":
            let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for block in content where block["type"] as? String == "tool_use" {
                let input = block["input"] as? [String: Any] ?? [:]
                if let url = input["url"] as? String, let id = block["id"] as? String { fetches[id] = url }
                let detail = (input["query"] ?? input["url"]).map { "\($0)" } ?? ""
                onActivity?("\(block["name"] as? String ?? "tool") \(detail)")
            }
        case "user":
            guard let toolResult = event["tool_use_result"] as? [String: Any] else { return }
            // WebSearch: tool_use_result.results[].content[].url
            for case let entry as [String: Any] in toolResult["results"] as? [Any] ?? [] {
                for case let hit as [String: Any] in entry["content"] as? [Any] ?? [] {
                    if let url = hit["url"] as? String { result.groundedURLs.insert(normalize(url)) }
                }
            }
            // WebFetch: only a page that actually came back counts, not the URL asked for.
            if let code = (toolResult["code"] as? NSNumber)?.intValue, (200..<300).contains(code) {
                if let url = toolResult["url"] as? String { result.groundedURLs.insert(normalize(url)) }
                let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
                for block in content {
                    if let id = block["tool_use_id"] as? String, let asked = fetches[id] {
                        result.groundedURLs.insert(normalize(asked))
                    }
                }
            }
        case "result":
            result.reported = true
            result.isError = event["is_error"] as? Bool ?? false
            result.text = event["result"] as? String ?? ""
            result.structured = event["structured_output"] as? [String: Any]
            result.costUSD = (event["total_cost_usd"] as? NSNumber)?.doubleValue ?? 0
        default:
            break
        }
    }

    private static let trackingParameters: Set<String> = ["fbclid", "gclid", "ref", "ref_src", "spm"]

    /// Compares URLs loosely: scheme, www./m. host prefixes, trailing slash,
    /// fragment and tracking parameters do not count.
    static func normalize(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed), var host = components.host?.lowercased() else {
            return trimmed.lowercased()
        }
        for prefix in ["www.", "m."] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        host = host.replacingOccurrences(of: ".m.", with: ".")
        components.queryItems = components.queryItems?.filter {
            !$0.name.lowercased().hasPrefix("utm_") && !trackingParameters.contains($0.name.lowercased())
        }
        var path = components.percentEncodedPath.removingPercentEncoding ?? components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        var key = host + path
        if let query = components.queryItems, !query.isEmpty {
            key += "?" + query.map { "\($0.name)=\($0.value ?? "")" }.sorted().joined(separator: "&")
        }
        return key.lowercased()
    }
}

private final class StderrCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        if data.count < 64 * 1024 { data.append(chunk) }
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
