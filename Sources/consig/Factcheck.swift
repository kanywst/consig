import Foundation

struct Claim: Codable, Sendable {
    let id: Int
    let text: String
    let speaker: Speaker
    let score: Double
    let at: Date
}

enum Verdict: String, Codable, Sendable {
    case `true`, `false`, misleading, unverifiable, misheard

    var mark: String {
        switch self {
        case .true: "✓"
        case .false: "✗"
        case .misleading: "△"
        case .unverifiable: "?"
        case .misheard: "👂"
        }
    }
}

struct Finding: Codable, Sendable {
    let claimID: Int
    let verdict: Verdict
    let summary: String
    let correction: String
    let sources: [String]
    let costUSD: Double
    /// The check itself failed (error, timeout, budget cap), as opposed to a
    /// verdict of unverifiable. Failed claims may be checked again later.
    var failed = false
}

struct FactcheckOptions {
    var gateModel = "haiku"
    var verifyModel = "sonnet"
    var threshold = 0.5
    var parallel = 2
    var budgetUSD = 3.0
    var maxAge: TimeInterval = 90
    var maxQueue = 8
    /// Recordings and replays: nothing goes stale and nothing is dropped.
    var offline = false
    /// Most lines sent to one triage call; the rest wait for the next one.
    var gateBatch = 25
    var replyLanguage = "Japanese"
    var context: String?
}

// MARK: - stage 1: gate

/// Cheap, tool-less pass over the newest lines: pulls out self-contained claims
/// and scores how worth checking each one is (ClaimBuster-style).
enum Gate {
    static let schema = """
    {"type":"object","properties":{"claims":{"type":"array","items":{"type":"object","properties":{\
    "claim":{"type":"string"},"speaker":{"type":"string","enum":["me","them"]},\
    "checkworthiness":{"type":"number"}},"required":["claim","speaker","checkworthiness"]}}},"required":["claims"]}
    """

    static func systemPrompt(_ options: FactcheckOptions) -> String {
        var prompt = """
        You triage a live speech-to-text transcript for a fact-checker. [自分] is the user ("me"), [相手] is the \
        other side or a video ("them"). The transcript has recognition errors.

        From the NEW lines only (earlier lines are context), extract factual claims that can be checked against \
        public sources: numbers, dates, history, names, science, technology, laws and rules, quotes, prices, \
        records. Rewrite each as one self-contained sentence in the transcript's language: resolve pronouns from \
        context, keep numbers exactly as spoken, and fix recognition errors when the context makes the intended word \
        clear (homophones and digit/word mix-ups such as "2本の人口" for "日本の人口").

        Skip opinions, plans, feelings, questions, greetings, small talk, and anything that only the speakers \
        could know. Skip claims already listed under "Already checked". If a sentence cannot be made unambiguous, \
        skip it.

        checkworthiness from 0 to 1: 0.9 a specific, consequential, checkable fact (a number, a date, a record); \
        0.6 a checkable but minor fact; 0.3 vague or common knowledge; 0 not a claim.
        Return {"claims": []} when there is nothing.
        """
        if let context = options.context, !context.isEmpty {
            prompt += "\n\nBackground the user gave for this session:\n\(context)"
        }
        return prompt
    }

    static func prompt(context: [Utterance], new: [Utterance], recentClaims: [String]) -> String {
        func line(_ u: Utterance) -> String { "[\(u.speaker.label)] \(u.text)" }
        var s = ""
        if !context.isEmpty { s += "Earlier lines (context only):\n\(context.map(line).joined(separator: "\n"))\n\n" }
        s += "NEW lines:\n\(new.map(line).joined(separator: "\n"))"
        if !recentClaims.isEmpty { s += "\n\nAlready checked:\n\(recentClaims.map { "- \($0)" }.joined(separator: "\n"))" }
        return s
    }

    static func parse(_ structured: [String: Any]?) -> [(text: String, speaker: Speaker, score: Double)] {
        let items = structured?["claims"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let text = item["claim"] as? String, !text.isEmpty else { return nil }
            let speaker = Speaker(rawValue: item["speaker"] as? String ?? "") ?? .them
            let score = (item["checkworthiness"] as? NSNumber)?.doubleValue ?? 0
            return (text, speaker, score)
        }
    }
}

// MARK: - stage 2: verify

/// Grounded check of one claim. The verdict is only trusted when it cites URLs
/// that the tools actually returned; otherwise it is downgraded to unverifiable.
enum Verifier {
    static let schema = """
    {"type":"object","properties":{\
    "verdict":{"type":"string","enum":["true","false","misleading","unverifiable","misheard"]},\
    "summary":{"type":"string"},"correction":{"type":"string"},\
    "sources":{"type":"array","items":{"type":"string"}}},\
    "required":["verdict","summary","correction","sources"]}
    """

    static func systemPrompt(_ options: FactcheckOptions) -> String {
        """
        You check one claim heard in a live conversation. Always call WebSearch at least once before answering, \
        even when you are sure: the user only trusts verdicts backed by sources you actually found. Use at most 2 \
        searches, and open a page only if the snippets are not enough. Then return:
        - verdict: "true", "false", "misleading" (partly true, missing context, exaggerated), "unverifiable" \
        (sources disagree or nothing reliable found), or "misheard" (the claim is almost certainly a \
        speech-recognition error, e.g. a wrong name that sounds like the right one).
        - summary: one short sentence in \(options.replyLanguage) on what the sources say.
        - correction: for false, misleading or misheard, the accurate statement in \(options.replyLanguage); \
        otherwise "".
        - sources: URLs from your search results or fetched pages that support the verdict. Never write a URL \
        you did not see in a tool result.
        Prefer primary and official sources. When unsure, say "unverifiable": a wrong verdict is worse than none.
        """
    }

    static let maxCostPerClaim = 0.5

    static func check(_ claim: Claim, options: FactcheckOptions, cap: Double,
                      onActivity: @escaping @Sendable (String) -> Void) async -> Finding {
        let call = ClaudeCall(
            model: options.verifyModel,
            systemPrompt: systemPrompt(options),
            prompt: "Claim: \(claim.text)",
            tools: ["WebSearch", "WebFetch"],
            schema: schema,
            maxBudgetUSD: cap,
            timeout: 90)
        let result = try? await call.run(onActivity: onActivity)
        guard let result, !result.isError, let output = result.structured else {
            return Finding(claimID: claim.id, verdict: .unverifiable, summary: "check failed", correction: "",
                           sources: [], costUSD: result?.costUSD ?? cap, failed: true)
        }
        return ground(claimID: claim.id, output: output, groundedURLs: result.groundedURLs, cost: result.costUSD)
    }

    /// Keeps only cited URLs that a tool really produced. A true/false/misleading
    /// verdict without any such source is downgraded to unverifiable.
    static func ground(claimID: Int, output: [String: Any], groundedURLs: Set<String>, cost: Double) -> Finding {
        var verdict = Verdict(rawValue: output["verdict"] as? String ?? "") ?? .unverifiable
        var summary = output["summary"] as? String ?? ""
        let correction = output["correction"] as? String ?? ""
        let cited = output["sources"] as? [String] ?? []
        let sources = cited.filter { groundedURLs.contains(ClaudeCall.normalize($0)) }
        if sources.isEmpty, [.true, .false, .misleading].contains(verdict) {
            verdict = .unverifiable
            summary = "(no source from the search backs this) " + summary
        }
        return Finding(claimID: claimID, verdict: verdict, summary: summary, correction: correction,
                       sources: sources, costUSD: cost)
    }
}

// MARK: - repeat detection

/// Recognises a claim that was already checked, so it is not searched again.
/// Character-bigram Jaccard works for Japanese, which has no word spaces.
struct ClaimMatcher {
    var threshold = 0.6

    static func bigrams(_ s: String) -> Set<String> {
        let half = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        let chars = Array(half.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation })
        guard chars.count > 1 else { return Set(chars.map(String.init)) }
        return Set((0..<chars.count - 1).map { String(chars[$0...$0 + 1]) })
    }

    func similarity(_ a: String, _ b: String) -> Double {
        let x = Self.bigrams(a), y = Self.bigrams(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        return Double(x.intersection(y).count) / Double(x.union(y).count)
    }

    /// Numbers decide most claims, so two claims only match when they contain
    /// the same numbers (333m vs 334m, 1600 vs 1700 are different claims).
    static func numbers(_ s: String) -> [String] {
        let half = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        let kanji: Set<Character> = ["〇", "一", "二", "三", "四", "五", "六", "七", "八", "九", "十", "百", "千", "万", "億", "兆"]
        var tokens: [String] = [], current = "", kind = 0  // 1 digits, 2 kanji numerals
        for ch in half {
            let k = ch.isASCII && ch.isNumber ? 1 : (kanji.contains(ch) ? 2 : (ch == "." || ch == "," ? -1 : 0))
            if k == -1, kind == 1 { if ch == "." { current.append(ch) }; continue }
            if k > 0, k == kind { current.append(ch); continue }
            if !current.isEmpty { tokens.append(current) }
            current = k > 0 ? String(ch) : ""
            kind = max(k, 0)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    func match(_ text: String, in claims: [Claim]) -> Claim? {
        let wanted = Self.numbers(text)
        return claims.filter { Self.numbers($0.text) == wanted }
            .map { ($0, similarity(text, $0.text)) }
            .filter { $0.1 >= threshold }
            .max { $0.1 < $1.1 }?.0
    }
}

// MARK: - coordinator

/// Utterances in, findings out. The gate runs on new lines as soon as it is
/// free; claims above the threshold wait in a priority queue and are verified
/// in parallel; stale claims and overflow are dropped lowest score first.
actor Factchecker {
    struct Events {
        var claim: @Sendable (Claim) -> Void
        var repeatClaim: @Sendable (Claim, Claim, Finding?) -> Void
        var finding: @Sendable (Claim, Finding) -> Void
        var activity: @Sendable (Int, String) -> Void
        var dropped: @Sendable (Claim, String) -> Void
        var notice: @Sendable (String) -> Void
    }

    private let options: FactcheckOptions
    private let events: Events
    private let matcher = ClaimMatcher()

    private var transcript: [Utterance] = []
    private var unseen: [Utterance] = []
    private var gateRunning = false
    private var claims: [Claim] = []
    private var findings: [Int: Finding] = [:]
    private var queue: [Claim] = []
    private var verifying = 0
    private var nextID = 1
    private(set) var spentUSD = 0.0
    /// Caps of the calls still running: counted against the budget until they report.
    private var reservedUSD = 0.0
    private var budgetWarned = false
    private static let gateCap = 0.05

    init(options: FactcheckOptions, events: Events) {
        self.options = options
        self.events = events
    }

    var budgetLeft: Double { options.budgetUSD - spentUSD - reservedUSD }

    /// Claims that count as already handled: verified, queued or being verified.
    /// Dropped and failed ones do not, so they can come up again.
    private var settledClaims: [Claim] {
        claims.filter { claim in
            if let finding = findings[claim.id] { return !finding.failed }
            return queue.contains { $0.id == claim.id } || inFlight.contains(claim.id)
        }
    }
    private var inFlight: Set<Int> = []

    func add(_ utterance: Utterance) {
        transcript.append(utterance)
        unseen.append(utterance)
        runGateIfIdle()
    }

    /// Recent transcript for ask / recap.
    func recent(seconds: TimeInterval) -> [Utterance] {
        let cutoff = Date().addingTimeInterval(-seconds)
        return transcript.filter { $0.at >= cutoff }
    }

    func claim(_ id: Int) -> Claim? { claims.first { $0.id == id } }

    func addCost(_ usd: Double) { spentUSD += usd }

    /// Reserves up to `cap` for an on-demand call (ask / recap); nil when out of budget.
    func reserve(_ cap: Double) -> Double? {
        let amount = min(cap, budgetLeft)
        guard amount >= 0.01 else { return nil }
        reservedUSD += amount
        return amount
    }

    func settle(reserved: Double, spent: Double) {
        reservedUSD -= reserved
        spentUSD += spent
    }

    /// Waits until every line has been triaged and every queued claim verified.
    func idle() -> Bool {
        guard !gateRunning, verifying == 0 else { return false }
        if !unseen.isEmpty || !queue.isEmpty { budgetExhaustedIfStuck() }
        return unseen.isEmpty && queue.isEmpty
    }

    private func budgetExhaustedIfStuck() {
        runGateIfIdle()
        startVerifications()
    }

    private func runGateIfIdle() {
        guard !gateRunning, !unseen.isEmpty else { return }
        guard budgetLeft >= Self.gateCap else { return budgetExhausted() }
        gateRunning = true
        reservedUSD += Self.gateCap
        // Two transcribers finalize independently; put lines back in spoken order.
        unseen.sort { $0.at < $1.at }
        let new = Array(unseen.prefix(options.gateBatch))
        unseen.removeFirst(new.count)
        let firstNew = transcript.count - unseen.count - new.count
        let context = Array(transcript[max(0, firstNew - 20)..<max(0, firstNew)])
        let recentClaims = settledClaims.suffix(30).map(\.text)
        let call = ClaudeCall(
            model: options.gateModel,
            systemPrompt: Gate.systemPrompt(options),
            prompt: Gate.prompt(context: context, new: new, recentClaims: recentClaims),
            schema: Gate.schema,
            maxBudgetUSD: Self.gateCap,
            timeout: 45)
        Task {
            let result = try? await call.run()
            self.gateFinished(result)
        }
    }

    private func gateFinished(_ result: ClaudeCall.Result?) {
        gateRunning = false
        reservedUSD -= Self.gateCap
        spentUSD += result?.costUSD ?? Self.gateCap
        if let result {
            if result.isError { events.notice("triage call failed") }
            for found in Gate.parse(result.structured) where found.score >= options.threshold {
                if let earlier = matcher.match(found.text, in: settledClaims) {
                    let repeated = Claim(id: earlier.id, text: found.text, speaker: found.speaker,
                                         score: found.score, at: Date())
                    events.repeatClaim(repeated, earlier, findings[earlier.id])
                    continue
                }
                let claim = Claim(id: nextID, text: found.text, speaker: found.speaker, score: found.score, at: Date())
                nextID += 1
                claims.append(claim)
                queue.append(claim)
                events.claim(claim)
            }
        } else {
            events.notice("triage call failed")
        }
        trimQueue()
        startVerifications()
        runGateIfIdle()
    }

    private func trimQueue() {
        queue.sort { $0.score > $1.score }
        guard !options.offline else { return }
        let now = Date()
        for claim in queue where now.timeIntervalSince(claim.at) > options.maxAge {
            events.dropped(claim, "too old")
        }
        queue.removeAll { now.timeIntervalSince($0.at) > options.maxAge }
        while queue.count > options.maxQueue {
            let dropped = queue.removeLast()
            events.dropped(dropped, "backlog")
        }
    }

    private func startVerifications() {
        trimQueue()
        while verifying < options.parallel, !queue.isEmpty {
            // Each call reserves its cap up front, so parallel calls cannot overshoot.
            let cap = min(Verifier.maxCostPerClaim, budgetLeft)
            guard cap >= 0.05 else { return budgetExhausted() }
            let claim = queue.removeFirst()
            verifying += 1
            inFlight.insert(claim.id)
            reservedUSD += cap
            let options = self.options
            let events = self.events
            Task {
                let finding = await Verifier.check(claim, options: options, cap: cap) {
                    events.activity(claim.id, $0)
                }
                self.verified(claim, finding, reserved: cap)
            }
        }
    }

    private func verified(_ claim: Claim, _ finding: Finding, reserved: Double) {
        verifying -= 1
        inFlight.remove(claim.id)
        reservedUSD -= reserved
        spentUSD += finding.costUSD
        findings[claim.id] = finding
        events.finding(claim, finding)
        startVerifications()
    }

    /// Out of budget: say so once and account for what will now never be checked.
    private func budgetExhausted() {
        guard verifying == 0, !gateRunning else { return }
        for claim in queue { events.dropped(claim, "budget") }
        queue.removeAll()
        if !unseen.isEmpty {
            events.notice("\(unseen.count) line(s) left untriaged: budget used up")
            unseen.removeAll()
        }
        guard !budgetWarned else { return }
        budgetWarned = true
        events.notice(String(format: "budget of $%.2f used up; no more checks this session (--budget)", options.budgetUSD))
    }
}
