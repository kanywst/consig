import Foundation

/// On-demand help during a session: ask about what was just said, or recap it.
enum Assistant {
    static func transcriptText(_ lines: [Utterance]) -> String {
        lines.map { "[\($0.speaker.label)] \($0.text)" }.joined(separator: "\n")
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
            No preamble.\(options.context.map { "\n\nBackground for this session:\n\($0)" } ?? "")
            """,
            prompt: "Transcript:\n\(transcriptText(transcript))\n\nQuestion: \(question)",
            tools: ["WebSearch", "WebFetch"],
            maxBudgetUSD: cap,
            timeout: 90)
        guard let result = try? await call.run() else { return ("(no answer)", cap) }
        return (result.isError ? "(no answer)" : result.text, result.costUSD)
    }

    static func recap(transcript: [Utterance], options: FactcheckOptions, cap: Double) async -> (String, Double) {
        guard !transcript.isEmpty else { return ("(nothing said yet)", 0) }
        let call = ClaudeCall(
            model: options.gateModel,
            systemPrompt: """
            Recap a stretch of a live conversation from its speech-to-text transcript ([自分] = the user, \
            [相手] = the other side). In \(options.replyLanguage): the main points in at most 5 bullets, then any \
            promises, numbers, dates or action items that were said. Keep it short.
            """,
            prompt: transcriptText(transcript),
            maxBudgetUSD: cap,
            timeout: 60)
        guard let result = try? await call.run() else { return ("(no recap)", cap) }
        return (result.isError ? "(no recap)" : result.text, result.costUSD)
    }
}
