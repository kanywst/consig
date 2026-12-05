import Foundation

/// Reading, searching, exporting and pruning saved sessions.
enum History {
    static func sessions() throws {
        let all = try SessionLog.list()
        if all.isEmpty { return print("no sessions in \(SessionLog.directory.path)") }
        for url in all {
            let entries = (try? SessionLog.read(url)) ?? []
            let lines = entries.filter { $0.kind == .utterance }.count
            let findings = entries.filter { $0.kind == .finding }
            let wrong = findings.filter { $0.verdict == .false || $0.verdict == .misleading }.count
            let cost = entries.last { $0.kind == .cost }?.costUSD ?? findings.compactMap(\.costUSD).reduce(0, +)
            print(String(format: "%@  %d lines, %d findings (%d wrong), $%.2f",
                         url.deletingPathExtension().lastPathComponent, lines, findings.count, wrong, cost))
        }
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
                Terminal.plain("         ↺ #\(id) \(entry.verdict?.mark ?? "⋯") again: \(entry.text)")
            case .ask: Terminal.plain("         ? \(entry.text)")
            case .answer: Terminal.answer("answer", entry.text)
            case .advice: Terminal.answer("findings", entry.text)
            case .recap: Terminal.answer("recap", entry.text)
            case .feedback: Terminal.plain("         #\(entry.claimID ?? 0) marked \(entry.text)")
            case .dropped, .cost: continue
            }
        }
    }

    static func search(_ query: String) throws {
        guard !query.isEmpty else { throw ConsigError("search needs text") }
        let clock = DateFormatter()
        clock.dateFormat = "yyyy-MM-dd HH:mm"
        var hits = 0
        for url in try SessionLog.list() {
            for entry in (try? SessionLog.read(url)) ?? []
            where [.utterance, .claim, .finding, .answer, .recap, .advice].contains(entry.kind)
                && entry.text.localizedCaseInsensitiveContains(query) {
                hits += 1
                let who = entry.speaker?.label ?? entry.kind.rawValue
                print("\(clock.string(from: entry.at))  \(url.deletingPathExtension().lastPathComponent)  [\(who)] \(entry.text)")
            }
        }
        if hits == 0 { print("no matches") }
    }

    static func export(_ key: String) throws {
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
                transcript.append("- `\(clock.string(from: entry.at))` **\(entry.speaker?.label ?? "")** \(entry.text)")
            case .claim:
                if let id = entry.claimID { claims[id] = entry.text }
            case .finding:
                guard let id = entry.claimID, let verdict = entry.verdict else { continue }
                var line = "- #\(id) \(verdict.mark) \(claims[id] ?? "")"
                if let correction = entry.correction, !correction.isEmpty { line += " → \(correction)" }
                line += " (\(entry.text))"
                for source in entry.sources ?? [] { line += " <\(source)>" }
                findings.append(line)
            case .answer, .recap, .advice:
                findings.append("- \(entry.kind.rawValue): \(entry.text.replacingOccurrences(of: "\n", with: " "))")
            default: continue
            }
        }
        print("# \(url.deletingPathExtension().lastPathComponent)\n")
        if !findings.isEmpty { print("## Findings\n\n\(findings.joined(separator: "\n"))\n") }
        print("## Transcript\n\n\(transcript.joined(separator: "\n"))")
    }

    static func prune(olderThanDays days: Int) throws {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        var removed = 0
        for url in try SessionLog.list() {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let modified = attributes[.modificationDate] as? Date, modified < cutoff {
                try FileManager.default.removeItem(at: url)
                removed += 1
            }
        }
        log("pruned \(removed) session(s) older than \(days) days")
    }

    static let consentNotice = """
    日本語:
      この通話は、内容の確認とメモのために録音・文字起こしをしています。音声は自分の端末内で文字起こしし、\
    確認したい事実の部分だけを AI の検索に使います。録音を望まない場合はお知らせください。

    English:
      I'm transcribing this call on my device to take notes and fact-check what's said. Only the specific \
    claims being checked are sent to an AI search service. Tell me if you'd rather I didn't.
    """
}
