import Foundation

/// Status messages go to stderr so stdout stays a clean transcript.
func log(_ message: String) {
    let tint = Terminal.stderrColor
    FileHandle.standardError.write(Data("\(tint ? "\u{1B}[2m" : "")\(message)\(tint ? "\u{1B}[0m" : "")\n".utf8))
}

enum Terminal {
    static let color = isatty(STDOUT_FILENO) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    static let stderrColor = isatty(STDERR_FILENO) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    static let reset = color ? "\u{1B}[0m" : ""
    static let dim = color ? "\u{1B}[2m" : ""
    static let bold = color ? "\u{1B}[1m" : ""
    static let cyan = color ? "\u{1B}[36m" : ""
    static let yellow = color ? "\u{1B}[33m" : ""
    static let green = color ? "\u{1B}[32m" : ""
    static let red = color ? "\u{1B}[31m" : ""
    static let magenta = color ? "\u{1B}[35m" : ""
    static let blue = color ? "\u{1B}[34m" : ""

    private static let lock = NSLock()
    private static let indent = "         "
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func utterance(_ u: Utterance) {
        let tint = u.speaker == .me ? cyan : yellow
        emit("\(dim)\(clock.string(from: u.at))\(reset) \(tint)\(u.speaker.label)\(reset) \(u.text)")
    }

    static func claim(_ c: Claim) {
        emit("\(indent)\(dim)#\(c.id) ⋯ \(c.text)\(reset)")
    }

    static func activity(_ id: Int, _ text: String) {
        emit("\(indent)\(dim)#\(id) … \(text)\(reset)")
    }

    /// Only wrong or misleading findings are loud; confirmations stay quiet.
    static func finding(_ c: Claim, _ f: Finding) {
        let tint: String
        switch f.verdict {
        case .false: tint = bold + red
        case .misleading: tint = bold + yellow
        case .misheard: tint = magenta
        case .true: tint = green
        case .unverifiable: tint = dim
        }
        var lines = ["\(indent)\(tint)#\(c.id) \(f.verdict.mark) \(c.text)\(reset)"]
        if !f.correction.isEmpty { lines.append("\(indent)   \(tint)→ \(f.correction)\(reset)") }
        if !f.summary.isEmpty { lines.append("\(indent)   \(dim)\(f.summary)\(reset)") }
        for source in f.sources.prefix(2) { lines.append("\(indent)   \(dim)\(source)\(reset)") }
        emit(lines.joined(separator: "\n"))
    }

    static func repeated(_ c: Claim, earlier: Claim, finding: Finding?) {
        let mark = finding?.verdict.mark ?? "⋯"
        let tint = finding?.verdict == .false ? bold + red : dim
        emit("\(indent)\(tint)↺ #\(earlier.id) \(mark) again: \(c.text)\(reset)")
    }

    static func dropped(_ c: Claim, reason: String) {
        emit("\(indent)\(dim)#\(c.id) skipped (\(reason))\(reset)")
    }

    static func answer(_ label: String, _ text: String) {
        let body = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "\(indent)\(blue)\($0)\(reset)" }.joined(separator: "\n")
        emit("\(indent)\(bold)\(blue)\(label)\(reset)\n\(body)")
    }

    static func plain(_ s: String) { emit(s) }

    private static func emit(_ s: String) {
        lock.lock()
        defer { lock.unlock() }
        print(s)
        fflush(stdout)
    }
}
