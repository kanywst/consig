import Foundation

/// Status messages go to stderr so stdout stays a clean transcript.
func log(_ message: String) {
    FileHandle.standardError.write(Data("\(Terminal.dim)\(message)\(Terminal.reset)\n".utf8))
}

enum Terminal {
    static let color = isatty(STDOUT_FILENO) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    static let reset = color ? "\u{1B}[0m" : ""
    static let dim = color ? "\u{1B}[2m" : ""
    static let bold = color ? "\u{1B}[1m" : ""
    static let cyan = color ? "\u{1B}[36m" : ""
    static let yellow = color ? "\u{1B}[33m" : ""
    static let green = color ? "\u{1B}[32m" : ""
    static let red = color ? "\u{1B}[31m" : ""
    static let magenta = color ? "\u{1B}[35m" : ""

    private static let lock = NSLock()
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func utterance(_ u: Utterance) {
        let tint = u.speaker == .me ? cyan : yellow
        emit("\(dim)\(clock.string(from: u.at))\(reset) \(tint)\(u.speaker.label)\(reset) \(u.text)")
    }

    static func advice(_ text: String, at date: Date) {
        let lines = text.split(separator: "\n").map { line -> String in
            let tint: String
            switch line.first {
            case "✓": tint = green
            case "✗": tint = red
            case "△", "?": tint = yellow
            default: tint = magenta
            }
            return "         \(bold)\(tint)\(line)\(reset)"
        }
        emit(lines.joined(separator: "\n"))
    }

    static func activity(_ text: String) {
        emit("         \(dim)… \(text)\(reset)")
    }

    private static func emit(_ s: String) {
        lock.lock()
        defer { lock.unlock() }
        print(s)
        fflush(stdout)
    }
}
