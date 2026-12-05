import Foundation

/// Append-only JSONL record of one session under ~/.consig/sessions.
final class SessionLog {
    enum Kind: String, Codable {
        case utterance, claim, repeatClaim = "repeat", finding, dropped, ask, answer, recap, feedback, cost
        case advice  // sessions recorded before the two-stage pipeline
    }

    struct Entry: Codable {
        var at: Date
        var kind: Kind
        var text: String
        var speaker: Speaker?
        var claimID: Int?
        var score: Double?
        var verdict: Verdict?
        var correction: String?
        var sources: [String]?
        var costUSD: Double?
    }

    static var home: URL {
        if let custom = ProcessInfo.processInfo.environment["CONSIG_HOME"] {
            return URL(fileURLWithPath: custom)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let current = home.appendingPathComponent(".consig")
        // Sessions saved before the rename lived in ~/.consigliere: move them once.
        let old = home.appendingPathComponent(".consigliere")
        if !FileManager.default.fileExists(atPath: current.path), FileManager.default.fileExists(atPath: old.path) {
            try? FileManager.default.moveItem(at: old, to: current)
        }
        return current
    }

    static var directory: URL { home.appendingPathComponent("sessions") }

    let url: URL
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "consig.log")
    /// Lines heard so far; a session where nothing was heard is not kept.
    private(set) var utterances = 0
    private var discarded = false
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    init(title: String) throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        Self.tightenPermissions()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let slug = title.replacingOccurrences(of: "[^\\p{L}\\p{N}._-]+", with: "-", options: .regularExpression)
        let base = "\(formatter.string(from: Date()))-\(slug)"
        // O_EXCL: never truncate another session that got the same name.
        var candidate = Self.directory.appendingPathComponent("\(base).jsonl")
        var fd = open(candidate.path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND, 0o600)
        var suffix = 2
        while fd < 0, errno == EEXIST, suffix < 100 {
            candidate = Self.directory.appendingPathComponent("\(base)-\(suffix).jsonl")
            fd = open(candidate.path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND, 0o600)
            suffix += 1
        }
        guard fd >= 0 else { throw ConsigError("cannot create \(candidate.path): \(String(cString: strerror(errno)))") }
        url = candidate
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Sessions written by early versions were world-readable; fix them up.
    static func tightenPermissions() {
        chmod(directory.path, 0o700)
        for url in (try? list()) ?? [] {
            var info = stat()
            if stat(url.path, &info) == 0, info.st_mode & 0o077 != 0 { chmod(url.path, 0o600) }
        }
    }

    func write(_ entry: Entry) {
        queue.async {
            guard !self.discarded, var data = try? Self.encoder.encode(entry) else { return }
            if entry.kind == .utterance { self.utterances += 1 }
            data.append(0x0A)
            try? self.handle.write(contentsOf: data)
        }
    }

    func record(_ utterance: Utterance) {
        write(Entry(at: utterance.at, kind: .utterance, text: utterance.text, speaker: utterance.speaker))
    }

    var heardAnything: Bool { queue.sync { utterances > 0 && !discarded } }

    func close() {
        queue.sync { try? handle.close() }
    }

    /// Deletes the file now; later writes are dropped (`forget`, or nothing heard).
    func discard() {
        queue.sync {
            discarded = true
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - reading

    static func list() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        // By name without the extension: "…-title" before "…-title-2", so "last" is the newest.
        return files.filter { $0.pathExtension == "jsonl" }
            .sorted { $0.deletingPathExtension().lastPathComponent < $1.deletingPathExtension().lastPathComponent }
    }

    static func find(_ key: String) throws -> URL {
        if key.contains("/") || key.hasSuffix(".jsonl"), FileManager.default.fileExists(atPath: key) {
            return URL(fileURLWithPath: key)
        }
        let all = try list()
        let url = key == "last" ? all.last : all.last { $0.lastPathComponent.contains(key) }
        guard let url else { throw ConsigError("no session matching \(key)") }
        return url
    }

    static func read(_ url: URL) throws -> [Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // Lenient: a line cut off mid-character (disk full, power loss) costs
        // only that line, not the whole session.
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        return text.split(separator: "\n").compactMap { try? decoder.decode(Entry.self, from: Data($0.utf8)) }
    }
}
