import Foundation
import Testing
@testable import consig

/// Records what a Factchecker reports.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var claims: [Claim] = []
    private(set) var repeats: [(Claim, Claim)] = []
    private(set) var findings: [(Claim, Finding)] = []
    private(set) var dropped: [(Claim, String)] = []
    private(set) var notices: [String] = []

    var events: Factchecker.Events {
        .init(
            claim: { c in self.lock.withLock { self.claims.append(c) } },
            repeatClaim: { c, earlier, _ in self.lock.withLock { self.repeats.append((c, earlier)) } },
            finding: { c, f in self.lock.withLock { self.findings.append((c, f)) } },
            activity: { _, _ in },
            dropped: { c, reason in self.lock.withLock { self.dropped.append((c, reason)) } },
            notice: { n in self.lock.withLock { self.notices.append(n) } })
    }

    func snapshot<T>(_ read: (Recorder) -> T) -> T { lock.withLock { read(self) } }
}

/// Runs the real coordinator against a fake `claude` (Fixtures/fake-claude).
/// Serialized: the fake is selected through process-wide environment variables.
@Suite(.serialized) struct FactcheckerTests {
    init() throws {
        let fake = try #require(Bundle.module.url(forResource: "fake-claude", withExtension: nil, subdirectory: "Fixtures"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        setenv("CONSIG_CLAUDE", fake.path, 1)
        for key in ["FAKE_MODE", "FAKE_GATE_SLEEP", "FAKE_VERIFY_SLEEP", "ANTHROPIC_API_KEY"] { unsetenv(key) }
    }

    private func line(_ text: String, _ offset: TimeInterval = 0) -> Utterance {
        Utterance(at: Date().addingTimeInterval(offset), speaker: .them, text: text)
    }

    private func drain(_ checker: Factchecker, timeout: TimeInterval = 30) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !checker.idle() {
            guard Date() < deadline else { Issue.record("checker never became idle"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func options(budget: Double = 3) -> FactcheckOptions {
        var options = FactcheckOptions()
        options.budgetUSD = budget
        options.offline = true
        return options
    }

    @Test func checksClaimsAndGroundsThem() async throws {
        let recorder = Recorder()
        let checker = Factchecker(options: options(), events: recorder.events)
        await checker.add(line("CLAIM:東京タワーは333m"))
        await checker.add(line("CLAIM:東京タワーは500m FALSE"))
        await checker.add(line("CLAIM:富士山は3776m NOSOURCE"))
        try await drain(checker)
        let verdicts = recorder.snapshot { Dictionary(uniqueKeysWithValues: $0.findings.map { ($0.0.text, $0.1) }) }
        #expect(verdicts.count == 3)
        #expect(verdicts["東京タワーは333m"]?.verdict == .true)
        #expect(verdicts["東京タワーは500m FALSE"]?.verdict == .false)
        #expect(verdicts["富士山は3776m NOSOURCE"]?.verdict == .unverifiable)
        #expect(verdicts["富士山は3776m NOSOURCE"]?.downgraded == true)
    }

    @Test func repeatsReuseTheEarlierVerdictOnlyWhenCompatible() async throws {
        let recorder = Recorder()
        let checker = Factchecker(options: options(), events: recorder.events)
        await checker.add(line("CLAIM:日本の首都は京都である FALSE"))
        try await drain(checker)
        // The gate says "repeat of #1" for a negation: the matcher's polarity check must refuse it.
        await checker.add(line("CLAIM:日本の首都は京都ではない REPEAT#1"))
        await checker.add(line("CLAIM:日本の首都は京都である REPEAT#1"))
        try await drain(checker)
        let (claims, repeats) = recorder.snapshot { ($0.claims.map(\.text), $0.repeats.map(\.0.text)) }
        #expect(claims == ["日本の首都は京都である FALSE", "日本の首都は京都ではない"])
        #expect(repeats == ["日本の首都は京都である"])
    }

    /// The gate waits while a check holds the rest of the budget, and still runs
    /// once it reports: the last lines are never lost (review M1/M2).
    @Test func lastLinesSurviveAReservationSqueeze() async throws {
        setenv("FAKE_VERIFY_SLEEP", "1", 1)
        defer { unsetenv("FAKE_VERIFY_SLEEP") }
        let recorder = Recorder()
        // 0.25: after the first triage ($0.01) a check reserves $0.20, leaving
        // less than a triage cap ($0.05) until it reports.
        let checker = Factchecker(options: options(budget: 0.25), events: recorder.events)
        await checker.add(line("CLAIM:一つ目の主張は1です"))
        try await Task.sleep(for: .milliseconds(500))
        await checker.add(line("CLAIM:二つ目の主張は2です"))
        try await drain(checker)
        let (findings, notices) = recorder.snapshot { ($0.findings.map(\.0.text), $0.notices) }
        #expect(findings.contains("二つ目の主張は2です"))
        #expect(!notices.contains { $0.contains("budget") })
    }

    @Test func runningOutOfBudgetWarnsOnce() async throws {
        let recorder = Recorder()
        let checker = Factchecker(options: options(budget: 0.07), events: recorder.events)
        await checker.add(line("CLAIM:一つ目は1"))
        try await drain(checker)
        for i in 0..<5 { await checker.add(line("CLAIM:追加の主張\(i + 2)")) }
        try await drain(checker)
        let notices = recorder.snapshot { $0.notices.filter { $0.contains("used up") } }
        #expect(notices.count == 1)
        #expect(await checker.spentUSD <= 0.07 + 1e-9)
    }

    @Test func missingClaudeTurnsCheckingOffAndCostsNothing() async throws {
        setenv("FAKE_MODE", "nolaunch", 1)
        defer { unsetenv("FAKE_MODE") }
        let recorder = Recorder()
        let checker = Factchecker(options: options(), events: recorder.events)
        for i in 0..<6 {
            await checker.add(line("CLAIM:主張\(i)"))
            try await drain(checker)
        }
        let notices = recorder.snapshot { $0.notices }
        #expect(notices.contains { $0.contains("fact-checking is off") })
        #expect(await checker.spentUSD == 0)
    }
}
