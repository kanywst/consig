import Foundation

enum Speaker: String, Codable, Sendable {
    case me
    case them

    var label: String { self == .me ? "自分" : "相手" }
}

struct Utterance: Codable, Sendable {
    let at: Date
    let speaker: Speaker
    let text: String
}

struct ConsigError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func check(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else { throw ConsigError("\(what) failed (OSStatus \(status))") }
}
