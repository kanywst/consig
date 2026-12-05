import AVFoundation
import Darwin
import Foundation

/// macOS attributes privacy permissions to the "responsible" process. Started
/// from a terminal, that is the terminal app, which usually has no usage string
/// for system audio, so no prompt appears and the tap just delivers silence.
/// Re-launching ourselves with responsibility disclaimed makes consig its own
/// responsible process: macOS then asks for consig, using our embedded Info.plist.
enum Responsibility {
    private static let marker = "CONSIG_DISCLAIMED"

    /// Re-execs the current process disclaimed and exits with the child's status.
    /// Returns only in the child, or if disclaiming is unavailable.
    static func disclaimIfNeeded() {
        guard ProcessInfo.processInfo.environment[marker] == nil else { return }
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim")
        else { return }
        let disclaim = unsafeBitCast(symbol, to: Disclaim.self)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        guard disclaim(&attr, 1) == 0 else { return }

        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let argv: [UnsafeMutablePointer<CChar>?] = CommandLine.arguments.map { strdup($0) } + [nil]
        var env = ProcessInfo.processInfo.environment
        env[marker] = "1"
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]

        // The child shares our process group, so the terminal's Ctrl-C reaches it
        // directly; the parent only waits.
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        var pid: pid_t = 0
        let status = posix_spawn(&pid, path, nil, &attr, argv, envp)
        guard status == 0 else {
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
            return
        }
        var result: Int32 = 0
        while waitpid(pid, &result, 0) == -1 && errno == EINTR {}
        let exited = (result & 0x7F) == 0
        exit(exited ? (result >> 8) & 0xFF : 128 + (result & 0x7F))
    }
}

/// System audio recording permission (TCC service kTCCServiceAudioCapture).
/// There is no public API for it; this is the TCC SPI that AudioCap and others use.
enum AudioCapturePermission {
    enum Status { case authorized, denied, unknown }

    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static func status() -> Status {
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
        guard let handle, let symbol = dlsym(handle, "TCCAccessPreflight") else { return .unknown }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .unknown
        }
    }

    static func request() async -> Bool {
        typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
        guard let handle, let symbol = dlsym(handle, "TCCAccessRequest") else { return false }
        let request = unsafeBitCast(symbol, to: Request.self)
        return await withCheckedContinuation { continuation in
            request(service, nil) { continuation.resume(returning: $0) }
        }
    }
}

enum Permissions {
    static let systemAudioHelp = "System Settings > Privacy & Security > Screen & System Audio Recording > System Audio Recording Only"
    static let micHelp = "System Settings > Privacy & Security > Microphone"

    static func ensureMicrophone() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            log("asking for microphone access...")
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
        default: break
        }
        throw ConsigError("microphone access denied. Allow consig in \(micHelp), or run with --no-mic")
    }

    static func ensureSystemAudio() async throws {
        switch AudioCapturePermission.status() {
        case .authorized: return
        case .denied:
            throw ConsigError("system audio recording denied. Allow consig in \(systemAudioHelp), or run with --no-system")
        case .unknown:
            log("asking for system audio recording access...")
            if await AudioCapturePermission.request() { return }
            throw ConsigError("system audio recording not granted. Allow consig in \(systemAudioHelp), or run with --no-system")
        }
    }

    static func report() {
        let mic: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = "granted"
        case .notDetermined: mic = "not asked yet"
        default: mic = "denied (\(micHelp))"
        }
        let system: String
        switch AudioCapturePermission.status() {
        case .authorized: system = "granted"
        case .denied: system = "denied (\(systemAudioHelp))"
        case .unknown: system = "not asked yet"
        }
        print("microphone:   \(mic)")
        print("system audio: \(system)")
    }
}
