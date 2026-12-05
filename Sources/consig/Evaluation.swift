import Foundation

/// Scores the verifier on labelled claims, so a model or prompt change can be
/// compared before it is used live. File: one JSON object per line,
/// {"claim": "...", "expected": "true|false|misleading|unverifiable|misheard"}.
enum Evaluation {
    struct Case: Decodable {
        let claim: String
        let expected: Verdict
    }

    static func run(_ config: Config) async throws {
        let path = config.positional.first ?? "eval/claims.jsonl"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw ConsigError("cannot read \(path) (run from the repository, or pass a claims file)")
        }
        try ClaudeCall.preflight()
        let cases = try text.split(separator: "\n").filter { !$0.hasPrefix("//") && !$0.allSatisfy(\.isWhitespace) }
            .map { try JSONDecoder().decode(Case.self, from: Data($0.utf8)) }
        let options = config.factcheck
        log("checking \(cases.count) claims with \(options.verifyModel), \(options.parallel) at a time...")

        var results = [(Case, Finding)?](repeating: nil, count: cases.count)
        var next = 0
        var spent = 0.0, reserved = 0.0
        await withTaskGroup(of: (Int, Finding, Double).self) { group in
            func launch() {
                let cap = min(Verifier.maxCostPerClaim, options.budgetUSD - spent - reserved)
                guard next < cases.count, cap >= 0.05 else { return }
                let index = next
                next += 1
                reserved += cap
                let claim = Claim(id: index + 1, text: cases[index].claim, speaker: .them, score: 1, at: Date())
                group.addTask {
                    (index, await Verifier.check(claim, options: options, cap: cap) { _ in }, cap)
                }
            }
            for _ in 0..<options.parallel { launch() }
            for await (index, finding, cap) in group {
                results[index] = (cases[index], finding)
                reserved -= cap
                spent += finding.costUSD
                launch()
            }
        }

        var correct = 0, grounded = 0, failed = 0, downgraded = 0, cost = 0.0
        for case let (c, finding)? in results {
            // A failed check is never right, even where "unverifiable" was expected.
            let ok = !finding.failed && finding.verdict == c.expected
            if ok { correct += 1 }
            if !finding.sources.isEmpty { grounded += 1 }
            if finding.failed { failed += 1 }
            if finding.downgraded { downgraded += 1 }
            cost += finding.costUSD
            let tint = ok ? Terminal.green : Terminal.red
            let mark = finding.failed ? "failed" : finding.verdict.mark
            print("\(tint)\(ok ? "PASS" : "FAIL")\(Terminal.reset) \(mark) (want \(c.expected.mark)) \(Terminal.clean(c.claim))")
            if !ok { print("     \(Terminal.dim)\(Terminal.clean(finding.summary))\(Terminal.reset)") }
        }
        let skipped = results.filter { $0 == nil }.count
        print(String(format: "\n%d/%d correct, %d with grounded sources, %d failed, %d downgraded, $%.3f",
                     correct, cases.count, grounded, failed, downgraded, cost)
              + (skipped > 0 ? ", \(skipped) skipped (--budget)" : ""))
        if correct < cases.count { exit(1) }
    }
}
