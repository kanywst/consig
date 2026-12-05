// swift-tools-version: 6.2
import Foundation
import PackageDescription

// Embed Info.plist in the binary so macOS shows usage strings for the
// microphone and system-audio-recording permission prompts.
let infoPlist = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Support/Info.plist").path

let package = Package(
    name: "consigliere",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "consig",
            path: "Sources/consig",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", infoPlist,
                ])
            ]
        )
    ]
)
