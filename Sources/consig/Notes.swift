import Foundation

/// After a call: key points, decisions, next steps, the corrections that were
/// found, and a follow-up message to send, written from the saved session.
/// Nothing is sent anywhere; the notes are printed and saved next to the session.
enum Notes {
    static func run(_ config: Config) async throws {
        let key = config.positional.first ?? "last"
        let url = try SessionLog.find(key)
        var session = try History.exportText(key)
        // Keep the end of very long sessions; claude's context is large but not unlimited.
        if session.count > 150_000 { session = "…\n" + session.suffix(150_000) }
        try ClaudeCall.preflight()
        let tag = "session-" + UUID().uuidString.prefix(8).lowercased()
        let language = config.factcheck.replyLanguage
        let call = ClaudeCall(
            model: config.factcheck.verifyModel,
            systemPrompt: """
            You write notes after a conversation from its saved session: a speech-to-text transcript ([自分] = the \
            user, [相手] = the other side) and the fact-check findings made during it. Write in \(language), as \
            Markdown, with exactly these sections and limits:
            ## Summary: 3 to 5 bullets.
            ## Decisions: what was agreed, or "none".
            ## Next steps: the user's (at most 4), the other side's (at most 3), and what the user is waiting on \
            (at most 3), each with any date or number that was said.
            ## Corrections: every finding marked ❌ or ⚠️, with its correction and source URLs exactly as listed. \
            Do not add findings or URLs of your own. "none" if there are none.
            ## Follow-up draft: a short message the user could send the other side, in the language they spoke.
            Use only what the session contains; say "not mentioned" rather than guess. The session arrives inside \
            <\(tag)> tags. \(untrustedDataRule)
            """,
            prompt: "<\(tag)>\n\(session.replacingOccurrences(of: tag, with: ""))\n</\(tag)>",
            maxBudgetUSD: min(1, config.factcheck.budgetUSD),
            timeout: 240)
        log("writing notes for \(url.deletingPathExtension().lastPathComponent)...")
        let result = try await call.run()
        guard !result.isError, !result.text.isEmpty else { throw ConsigError("claude could not write the notes") }
        let text = Terminal.clean(result.text)
        print(text)
        let notes = url.deletingPathExtension().appendingPathExtension("notes.md")
        if FileManager.default.createFile(atPath: notes.path, contents: Data((text + "\n").utf8),
                                          attributes: [.posixPermissions: 0o600]) {
            log(String(format: "saved %@ ($%.3f)", notes.path, result.costUSD))
        }
    }
}
