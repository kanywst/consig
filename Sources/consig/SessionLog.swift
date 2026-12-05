import Foundation

/// Append-only JSONL record of one session under ~/.consigliere/sessions.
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
        if let custom = ProcessInfo.processInfo.environment["CONSIGLIERE_HOME"] {
            return URL(fileURLWithPath: custom)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".consigliere")
    }

    static var directory: URL { home.appendingPathComponent("sessions") }

    let url: URL
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "consigliere.log")
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    init(title: String) throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let slug = title.replacingOccurrences(of: "[^\\p{L}\\p{N}._-]+", with: "-", options: .regularExpression)
        url = Self.directory.appendingPathComponent("\(formatter.string(from: Date()))-\(slug).jsonl")
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw ConsigError("cannot create \(url.path)") }
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ entry: Entry) {
        queue.async {
            guard var data = try? Self.encoder.encode(entry) else { return }
            data.append(0x0A)
            try? self.handle.write(contentsOf: data)
        }
    }

    func record(_ utterance: Utterance) {
        write(Entry(at: utterance.at, kind: .utterance, text: utterance.text, speaker: utterance.speaker))
    }

    func close() {
        queue.sync { try? handle.close() }
    }

    // MARK: - reading

    static func list() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return files.filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func find(_ key: String) throws -> URL {
        if FileManager.default.fileExists(atPath: key) { return URL(fileURLWithPath: key) }
        let all = try list()
        let url = key == "last" ? all.last : all.last { $0.lastPathComponent.contains(key) }
        guard let url else { throw ConsigError("no session matching \(key)") }
        return url
    }

    static func read(_ url: URL) throws -> [Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").compactMap { try? decoder.decode(Entry.self, from: Data($0.utf8)) }
    }
}
