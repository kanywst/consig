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
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let cases = try text.split(separator: "\n").filter { !$0.hasPrefix("//") }
            .map { try JSONDecoder().decode(Case.self, from: Data($0.utf8)) }
        let options = config.factcheck
        log("checking \(cases.count) claims with \(options.verifyModel), \(options.parallel) at a time...")

        var results = [(Case, Finding)?](repeating: nil, count: cases.count)
        var next = 0
        await withTaskGroup(of: (Int, Finding).self) { group in
            func launch() {
                guard next < cases.count else { return }
                let index = next
                next += 1
                let claim = Claim(id: index + 1, text: cases[index].claim, speaker: .them, score: 1, at: Date())
                group.addTask {
                    (index, await Verifier.check(claim, options: options, cap: Verifier.maxCostPerClaim) { _ in })
                }
            }
            for _ in 0..<options.parallel { launch() }
            for await (index, finding) in group {
                results[index] = (cases[index], finding)
                launch()
            }
        }

        var correct = 0, grounded = 0, cost = 0.0
        for case let (c, finding)? in results {
            let ok = finding.verdict == c.expected
            if ok { correct += 1 }
            if !finding.sources.isEmpty { grounded += 1 }
            cost += finding.costUSD
            let tint = ok ? Terminal.green : Terminal.red
            print("\(tint)\(ok ? "PASS" : "FAIL")\(Terminal.reset) \(finding.verdict.mark) (want \(c.expected.mark)) \(c.claim)")
            if !ok { print("     \(Terminal.dim)\(finding.summary)\(Terminal.reset)") }
        }
        print(String(format: "\n%d/%d correct, %d with grounded sources, $%.3f", correct, cases.count, grounded, cost))
    }
}
