import Foundation

/// Reading, searching, exporting and pruning saved sessions.
enum History {
    static func sessions() throws { print(try sessionsText()) }

    static func sessionsText() throws -> String {
        let all = try SessionLog.list()
        if all.isEmpty { return "no sessions in \(SessionLog.directory.path)" }
        var out: [String] = []
        for url in all {
            let entries = (try? SessionLog.read(url)) ?? []
            let lines = entries.filter { $0.kind == .utterance }.count
            let findings = entries.filter { $0.kind == .finding }
            let wrong = findings.filter { $0.verdict == .false || $0.verdict == .misleading }.count
            let cost = entries.last { $0.kind == .cost }?.costUSD ?? findings.compactMap(\.costUSD).reduce(0, +)
            out.append(String(format: "%@  %d lines, %d findings (%d wrong), $%.2f",
                              url.deletingPathExtension().lastPathComponent, lines, findings.count, wrong, cost))
        }
        return out.joined(separator: "\n")
    }

    /// The raw entries as one JSON array, for scripts.
    static func showJSON(_ key: String) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        let data = try encoder.encode(try SessionLog.read(try SessionLog.find(key)))
        print(String(decoding: data, as: UTF8.self))
    }

    static func show(_ key: String) throws {
        let entries = try SessionLog.read(try SessionLog.find(key))
        var claims: [Int: Claim] = [:]
        for entry in entries {
            switch entry.kind {
            case .utterance:
                if let speaker = entry.speaker {
                    Terminal.utterance(Utterance(at: entry.at, speaker: speaker, text: entry.text))
                }
            case .claim:
                guard let id = entry.claimID else { continue }
                claims[id] = Claim(id: id, text: entry.text, speaker: entry.speaker ?? .them,
                                   score: entry.score ?? 0, at: entry.at)
            case .finding:
                guard let id = entry.claimID, let claim = claims[id], let verdict = entry.verdict else { continue }
                Terminal.finding(claim, Finding(claimID: id, verdict: verdict, summary: entry.text,
                                                correction: entry.correction ?? "", sources: entry.sources ?? [],
                                                costUSD: entry.costUSD ?? 0))
            case .repeatClaim:
                guard let id = entry.claimID, claims[id] != nil else { continue }
                Terminal.plain("         🔁 #\(id) \(entry.verdict?.mark ?? "🔎") again: \(Terminal.clean(entry.text))")
            case .ask: Terminal.plain("         ? \(Terminal.clean(entry.text))")
            case .answer: Terminal.answer("answer", entry.text)
            case .advice: Terminal.answer("findings", entry.text)
            case .recap: Terminal.answer("recap", entry.text)
            case .feedback: Terminal.plain("         #\(entry.claimID ?? 0) marked \(Terminal.clean(entry.text))")
            case .dropped, .cost: continue
            }
        }
    }

    static func search(_ query: String) throws { print(try searchText(query)) }

    static func searchText(_ query: String, limit: Int = 500) throws -> String {
        guard !query.isEmpty else { throw ConsigError("search needs text") }
        var out: [String] = []
        let clock = DateFormatter()
        clock.dateFormat = "yyyy-MM-dd HH:mm"
        var hits = 0
        for url in try SessionLog.list() {
            for entry in (try? SessionLog.read(url)) ?? []
            where [.utterance, .claim, .finding, .answer, .recap, .advice].contains(entry.kind)
                && (entry.text + " " + (entry.correction ?? "")).localizedCaseInsensitiveContains(query) {
                hits += 1
                let who = entry.speaker?.label ?? entry.kind.rawValue
                var text = entry.text
                if let correction = entry.correction, !correction.isEmpty { text += " → " + correction }
                text = Terminal.clean(text).replacingOccurrences(of: "\n", with: " ")
                if hits <= limit {
                    out.append("\(clock.string(from: entry.at))  \(url.deletingPathExtension().lastPathComponent)  [\(who)] \(text)")
                }
            }
        }
        if hits == 0 { return "no matches" }
        if hits > limit { out.append("… \(hits - limit) more") }
        return out.joined(separator: "\n")
    }

    /// Untrusted text as inert Markdown: no HTML, links, images or code spans.
    static func md(_ s: String) -> String {
        var out = ""
        for ch in Terminal.clean(s).replacingOccurrences(of: "\n", with: " ") {
            if "\\`*_[]<>!|#~".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    static func export(_ key: String) throws { print(try exportText(key)) }

    static func exportText(_ key: String) throws -> String {
        let url = try SessionLog.find(key)
        let entries = try SessionLog.read(url)
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        var claims: [Int: String] = [:]
        var transcript: [String] = []
        var findings: [String] = []
        for entry in entries {
            switch entry.kind {
            case .utterance:
                transcript.append("- `\(clock.string(from: entry.at))` **\(entry.speaker?.label ?? "")** \(md(entry.text))")
            case .claim:
                if let id = entry.claimID { claims[id] = entry.text }
            case .finding:
                guard let id = entry.claimID, let verdict = entry.verdict else { continue }
                var line = "- #\(id) \(verdict.mark) \(md(claims[id] ?? ""))"
                if let correction = entry.correction, !correction.isEmpty { line += " → \(md(correction))" }
                line += " (\(md(entry.text)))"
                for source in entry.sources ?? [] {
                    let url = Terminal.cleanURL(source)
                    if url.hasPrefix("http"), !url.contains(">"), !url.contains(" ") { line += " <\(url)>" }
                }
                findings.append(line)
            case .answer, .recap, .advice:
                findings.append("- \(entry.kind.rawValue): \(md(entry.text))")
            default: continue
            }
        }
        var out = "# \(md(url.deletingPathExtension().lastPathComponent))\n\n"
        if !findings.isEmpty { out += "## Findings\n\n\(findings.joined(separator: "\n"))\n\n" }
        out += "## Transcript\n\n\(transcript.joined(separator: "\n"))"
        return out
    }

    static func prune(olderThanDays days: Double) throws {
        guard days >= 1 else { throw ConsigError("--days must be at least 1") }
        let cutoff = Date().addingTimeInterval(-days * 86400)
        var removed = 0
        for url in try SessionLog.list() {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let modified = attributes[.modificationDate] as? Date, modified < cutoff {
                try FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("notes.md"))
                removed += 1
            }
        }
        log("pruned \(removed) session(s) older than \(days.formatted()) days")
    }

    static let consentNotice = """
    日本語:
      この会話は、メモと事実確認のために私の PC で文字起こしをしています。音声そのものは外に出ませんが、\
    文字起こしした文章は事実確認のため Anthropic の AI (Claude) に送られ、確認する主張はウェブで検索され\
    ます。記録は私の PC に保存します。望まない場合はお知らせください。

    English:
      I'm transcribing this conversation on my computer to take notes and fact-check what's said. The audio \
    stays here, but the transcript text is sent to Anthropic's AI (Claude) to pick out and check claims, and \
    those claims are searched on the web. The transcript is saved on my computer. Tell me if you'd rather I \
    didn't.
    """
}
