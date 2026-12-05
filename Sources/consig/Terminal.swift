import Foundation

/// Status messages go to stderr so stdout stays a clean transcript.
/// Never throws: a closed or broken stderr (a dead `| tee`, a closed terminal)
/// must not abort the session, which the NSException-raising write(Data) would.
func log(_ message: String) {
    let message = Terminal.clean(message)
    let tint = Terminal.stderrColor
    Terminal.clearPartial()
    try? FileHandle.standardError.write(contentsOf: Data("\(tint ? "\u{1B}[2m" : "")\(message)\(tint ? "\u{1B}[0m" : "")\n".utf8))
}

enum Terminal {
    private static let noColor = !(ProcessInfo.processInfo.environment["NO_COLOR"] ?? "").isEmpty
    static let color = isatty(STDOUT_FILENO) == 1 && !noColor
    static let stderrColor = isatty(STDERR_FILENO) == 1 && !noColor

    /// Speech, model output, web titles and saved sessions are untrusted: strip
    /// anything a terminal would interpret (ESC/CSI/OSC sequences that rewrite
    /// lines, set the clipboard or hide link targets; C1 controls; bidi overrides)
    /// before it is printed. Colors are added after cleaning.
    static func clean(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x0A, 0x09: return true
            case 0x00...0x1F, 0x7F...0x9F: return false
            case 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F, 0x061C: return false
            default: return true
            }
        }))
    }

    /// A URL as it is safe to show: no fragment, no credentials, no controls.
    static func cleanURL(_ s: String) -> String {
        guard var components = URLComponents(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme)
        else { return clean(s) }
        components.fragment = nil
        components.user = nil
        components.password = nil
        return clean(components.string ?? s)
    }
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
        emit("\(dim)\(clock.string(from: u.at))\(reset) \(tint)\(u.speaker.label)\(reset) \(clean(u.text))")
    }

    static func claim(_ c: Claim) {
        emit("\(indent)\(dim)🔎 #\(c.id) \(clean(c.text))\(reset)")
    }

    static func activity(_ id: Int, _ text: String) {
        emit("\(indent)\(dim)🌐 #\(id) \(clean(text))\(reset)")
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
        let mark = f.failed ? "💥" : f.verdict.mark
        var lines = ["\(indent)\(tint)\(mark) #\(c.id) \(clean(c.text))\(reset)"]
        if !f.correction.isEmpty { lines.append("\(indent)   \(tint)👉 \(clean(f.correction))\(reset)") }
        if !f.summary.isEmpty { lines.append("\(indent)   \(dim)📝 \(clean(f.summary))\(reset)") }
        for source in f.sources.prefix(2) { lines.append("\(indent)   \(dim)🔗 \(cleanURL(source))\(reset)") }
        emit(lines.joined(separator: "\n"))
    }

    static func repeated(_ c: Claim, earlier: Claim, finding: Finding?) {
        let mark = finding?.verdict.mark ?? "🔎"
        let tint = finding?.verdict == .false ? bold + red : dim
        emit("\(indent)\(tint)🔁 #\(earlier.id) \(mark) again: \(clean(c.text))\(reset)")
    }

    static func dropped(_ c: Claim, reason: String) {
        emit("\(indent)\(dim)⏭️ #\(c.id) skipped (\(reason))\(reset)")
    }

    static func answer(_ label: String, _ text: String) {
        let body = clean(text).split(separator: "\n", omittingEmptySubsequences: false)
            .map { "\(indent)\(blue)\($0)\(reset)" }.joined(separator: "\n")
        emit("\(indent)\(bold)\(blue)\(label)\(reset)\n\(body)")
    }

    /// For text that contains untrusted parts, clean those parts before calling.
    static func plain(_ s: String) { emit(s) }

    private static func emit(_ s: String) {
        lock.lock()
        defer { lock.unlock() }
        clearPartialLocked()
        print(s)
        fflush(stdout)
    }

    // MARK: - words as they are being recognized

    nonisolated(unsafe) private static var partialShown = false
    static let showsPartials = color

    /// Draws the line being recognized in place, dimmed, until it is final.
    static func partial(_ speaker: Speaker, _ text: String) {
        guard showsPartials else { return }
        lock.lock()
        defer { lock.unlock() }
        let prefix = "\(speaker.label) … "
        let body = fit(clean(text).replacingOccurrences(of: "\n", with: " "), width: columns() - 12 - prefix.count * 2)
        fputs("\r\u{1B}[2K\(dim)\(indent)\(prefix)\(body)\(reset)", stdout)
        fflush(stdout)
        partialShown = true
    }

    static func clearPartial() {
        lock.lock()
        defer { lock.unlock() }
        clearPartialLocked()
    }

    private static func clearPartialLocked() {
        guard partialShown else { return }
        fputs("\r\u{1B}[2K", stdout)
        fflush(stdout)
        partialShown = false
    }

    private static func columns() -> Int {
        var size = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 else { return 80 }
        return Int(size.ws_col)
    }

    /// Keeps the end of the text (the newest words) within `width` cells;
    /// CJK and other wide characters take two.
    private static func fit(_ text: String, width: Int) -> String {
        var cells = 0
        var kept: [Character] = []
        for ch in text.reversed() {
            let wide = ch.unicodeScalars.first.map { $0.value >= 0x1100 } ?? false
            cells += wide ? 2 : 1
            if cells > max(10, width) { return "…" + String(kept.reversed()) }
            kept.append(ch)
        }
        return text
    }
}
