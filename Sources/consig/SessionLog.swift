import Foundation

/// Append-only JSONL record of one session under ~/.consigliere/sessions.
final class SessionLog {
    struct Entry: Codable {
        let at: Date
        let kind: String  // "utterance" | "advice"
        let speaker: Speaker?
        let text: String
    }

    static var directory: URL {
        if let custom = ProcessInfo.processInfo.environment["CONSIGLIERE_HOME"] {
            return URL(fileURLWithPath: custom).appendingPathComponent("sessions")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".consigliere/sessions")
    }

    let url: URL
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "consigliere.log")
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    init(title: String) throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let slug = title.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
        url = Self.directory.appendingPathComponent("\(formatter.string(from: Date()))-\(slug).jsonl")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    func record(_ utterance: Utterance) {
        write(Entry(at: utterance.at, kind: "utterance", speaker: utterance.speaker, text: utterance.text))
    }

    func recordAdvice(_ text: String) {
        write(Entry(at: Date(), kind: "advice", speaker: nil, text: text))
    }

    func close() {
        queue.sync { try? handle.close() }
    }

    private func write(_ entry: Entry) {
        queue.async {
            guard var data = try? self.encoder.encode(entry) else { return }
            data.append(0x0A)
            try? self.handle.write(contentsOf: data)
        }
    }

    // MARK: - reading

    static func list() throws -> [URL] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return files.filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func read(_ url: URL) throws -> [Entry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").compactMap { try? decoder.decode(Entry.self, from: Data($0.utf8)) }
    }
}
