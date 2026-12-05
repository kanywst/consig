import Foundation

/// On-demand help during a session: ask about what was just said, or recap it.
enum Assistant {
    /// The transcript inside a tag with a random suffix, which speech cannot close.
    static func transcriptText(_ lines: [Utterance]) -> String {
        let tag = "transcript-" + UUID().uuidString.prefix(8).lowercased()
        let body = lines.map { "[\($0.speaker.label)] \($0.text.replacingOccurrences(of: tag, with: ""))" }
        return "<\(tag)>\n\(body.joined(separator: "\n"))\n</\(tag)>"
    }

    static func ask(_ question: String, transcript: [Utterance], options: FactcheckOptions,
                    cap: Double) async -> (String, Double) {
        let call = ClaudeCall(
            model: options.verifyModel,
            systemPrompt: """
            You help the user during a live conversation. You get the recent speech-to-text transcript \
            ([自分] = the user, [相手] = the other side) and the user's question. Answer in \
            \(options.replyLanguage), in at most 5 short lines, so it can be read at a glance mid-conversation. \
            Search the web when the question needs facts you are not sure of, and cite the URLs you used. \
            No preamble. \(untrustedDataRule)\(options.context.map { "\n\nBackground for this session:\n\($0)" } ?? "")
            """,
            prompt: "\(transcriptText(transcript))\n\nQuestion: \(question)",
            tools: ["WebSearch"],
            maxBudgetUSD: cap,
            timeout: 90,
            maxSearches: 2)
        guard let result = try? await call.run() else { return ("(no answer)", 0) }
        return (result.isError ? "(no answer)" : markUngrounded(result.text, grounded: result.groundedURLs), result.costUSD)
    }

    /// Flags URLs in an answer that no search result contained: the model may
    /// have made them up.
    static func markUngrounded(_ text: String, grounded: Set<String>) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>()\[\]「」『』（）【】。、，]+"#) else { return text }
        var out = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard var range = Range(match.range, in: text) else { continue }
            // Sentence punctuation right after a link is not part of it.
            while let last = text[range].last, ".,;:!?'\"".contains(last) {
                range = range.lowerBound..<text.index(before: range.upperBound)
            }
            let url = String(text[range])
            if !grounded.contains(ClaudeCall.normalize(url)), let outRange = Range(NSRange(range, in: text), in: out) {
                out.replaceSubrange(outRange, with: url + " (unverified link)")
            }
        }
        return out
    }

    static func recap(transcript: [Utterance], options: FactcheckOptions, cap: Double) async -> (String, Double) {
        guard !transcript.isEmpty else { return ("(nothing said yet)", 0) }
        let call = ClaudeCall(
            model: options.gateModel,
            systemPrompt: """
            Recap a stretch of a live conversation from its speech-to-text transcript ([自分] = the user, \
            [相手] = the other side). In \(options.replyLanguage): the main points in at most 5 bullets, then any \
            promises, numbers, dates or action items that were said. Keep it short. \(untrustedDataRule)
            """,
            prompt: transcriptText(transcript),
            maxBudgetUSD: cap,
            timeout: 60,
            effort: "low")
        guard let result = try? await call.run() else { return ("(no recap)", 0) }
        return (result.isError ? "(no recap)" : result.text, result.costUSD)
    }
}
