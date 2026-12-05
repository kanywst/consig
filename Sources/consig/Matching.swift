import Foundation

/// Numbers as values, so 2000万, 二千万 and 2,000万 compare equal, and
/// 1.2億 equals 1億2千万. A leading "-" or "マイナス" makes a value negative.
enum JapaneseNumber {
    private static let digits: [Character: Double] = [
        "〇": 0, "零": 0, "一": 1, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
    ]
    private static let smallUnits: [Character: Double] = ["十": 10, "百": 100, "千": 1000]
    private static let bigUnits: [Character: Double] = ["万": 1e4, "億": 1e8, "兆": 1e12]

    static func values(in text: String) -> [Double] { scan(text).values.map(\.value) }

    /// The text with every number replaced by "#", so wording can be compared
    /// apart from how the numbers were written.
    static func masked(_ text: String) -> String {
        let (chars, numbers) = scan(text)
        var out = ""
        var i = 0
        for number in numbers {
            out += String(chars[i..<number.start]) + "#"
            i = number.end
        }
        return out + String(chars[i...])
    }

    /// Before the width transform, which would turn マイナス into half-width kana.
    private static func prepare(_ text: String) -> [Character] {
        let signed = text.replacingOccurrences(of: "マイナス", with: "-")
        return Array(signed.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? signed)
    }

    private static func scan(_ text: String) -> (chars: [Character], values: [(start: Int, end: Int, value: Double)]) {
        let chars = prepare(text)
        var values: [(start: Int, end: Int, value: Double)] = []
        var i = 0
        while i < chars.count {
            guard isNumberStart(chars[i]) else { i += 1; continue }
            let negative = i > 0 && (chars[i - 1] == "-" || chars[i - 1] == "−")
            let start = negative ? i - 1 : i
            var total = 0.0, section = 0.0, current = 0.0
            var sawDigit = false
            while i < chars.count {
                let ch = chars[i]
                if ch.isASCII, ch.isNumber {
                    var run = ""
                    while i < chars.count, (chars[i].isASCII && chars[i].isNumber) || chars[i] == "."
                            || (chars[i] == "," && i + 1 < chars.count && chars[i + 1].isASCII && chars[i + 1].isNumber) {
                        if chars[i] != "," { run.append(chars[i]) }
                        i += 1
                    }
                    current = Double(run) ?? 0
                    sawDigit = true
                    continue
                } else if let d = digits[ch] {
                    current = current * 10 + d
                    sawDigit = true
                } else if let unit = smallUnits[ch] {
                    section += (current == 0 ? 1 : current) * unit
                    current = 0
                    sawDigit = true
                } else if let unit = bigUnits[ch], sawDigit {
                    section += current
                    total += (section == 0 ? 1 : section) * unit
                    section = 0
                    current = 0
                } else {
                    break
                }
                i += 1
            }
            let value = total + section + current
            values.append((start, i, negative ? -value : value))
        }
        return (chars, values)
    }

    private static func isNumberStart(_ ch: Character) -> Bool {
        (ch.isASCII && ch.isNumber) || digits[ch] != nil || smallUnits[ch] != nil
    }
}

/// Recognises a claim that was already checked, so it is not searched again.
/// Deliberately strict: rechecking costs a few cents, while reusing a verdict
/// for a claim that only looks similar (a negation, swapped subjects, another
/// number) shows the user a wrong answer.
struct ClaimMatcher {
    var threshold = 0.85

    private static let negations = ["ない", "なかった", "ません", "ではな", "じゃな", "ず、", "ずに", "not ", "never ", "n't"]

    static func normalized(_ s: String) -> [Character] {
        let half = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        return Array(half.lowercased().filter { !$0.isWhitespace && !($0.isPunctuation && $0 != "-" && $0 != "#") })
    }

    static func isNegative(_ s: String) -> Bool {
        let lower = s.lowercased()
        return negations.contains { lower.contains($0) }
    }

    /// Order-aware similarity: 1 - edit distance / longer length. Numbers are
    /// masked (compatible() already requires equal values), so 1億2000万 and
    /// 1億2千万 do not count as different wording.
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = normalized(JapaneseNumber.masked(a)), y = normalized(JapaneseNumber.masked(b))
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var previous = Array(0...y.count)
        var current = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            current[0] = i
            for j in 1...y.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return 1 - Double(previous[y.count]) / Double(max(x.count, y.count))
    }

    /// Same numbers and same polarity are required before wording is compared.
    static func compatible(_ a: String, _ b: String) -> Bool {
        JapaneseNumber.values(in: a) == JapaneseNumber.values(in: b) && isNegative(a) == isNegative(b)
    }

    func match(_ text: String, in claims: [Claim]) -> Claim? {
        claims.filter { Self.compatible(text, $0.text) }
            .map { ($0, Self.similarity(text, $0.text)) }
            .filter { $0.1 >= threshold }
            .max { $0.1 < $1.1 }?.0
    }
}

/// On speakers the mic also hears the other side, so their words come back as
/// "me". A mic line that mostly repeats a system line heard within a few
/// seconds is that echo. Character bigrams, because Japanese has no spaces.
enum EchoFilter {
    static let window: TimeInterval = 3

    static func bigrams(_ s: String) -> Set<String> {
        let chars = ClaimMatcher.normalized(s)
        guard chars.count > 1 else { return [] }
        return Set((0..<chars.count - 1).map { String(chars[$0...$0 + 1]) })
    }

    /// Short lines ("はい", "そうですね") are left alone: repeating a short
    /// word back is normal conversation, not echo.
    static func isEcho(_ mine: Utterance, of theirs: Utterance) -> Bool {
        guard abs(mine.at.timeIntervalSince(theirs.at)) <= window else { return false }
        let a = bigrams(mine.text), b = bigrams(theirs.text)
        guard a.count >= 6, b.count >= 6 else { return false }
        let shared = Double(a.intersection(b).count)
        // Most of the mic line appears in the system line (the mic usually
        // catches only part of it), or the two are near-identical.
        return shared / Double(a.count) >= 0.8 || shared / Double(a.union(b).count) >= 0.6
    }
}

/// --terms: words the recognizer gets wrong. A line "term" goes to the triage
/// prompt as preferred spelling; "wrong -> right" is replaced in every line
/// before it is shown, saved or checked.
struct Vocabulary {
    var terms: [String] = []
    var replacements: [(String, String)] = []

    init() {}

    init(file path: String) throws {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if let arrow = line.range(of: "->") {
                let wrong = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                let right = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
                guard !wrong.isEmpty else { continue }
                replacements.append((wrong, right))
                if !right.isEmpty { terms.append(right) }
            } else {
                terms.append(line)
            }
        }
        // Longest first, so "東京タワー" is not half-replaced by a rule for "東京".
        replacements.sort { $0.0.count > $1.0.count }
        terms = Array(NSOrderedSet(array: terms)) as? [String] ?? terms
    }

    func apply(_ text: String) -> String {
        replacements.reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}
