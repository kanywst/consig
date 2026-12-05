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
    nonisolated(unsafe) static var child: pid_t = 0

    /// Already responsible for ourselves (started by launchd, Finder, or a
    /// disclaiming parent): nothing to do.
    private static func isOwnResponsibleProcess() -> Bool {
        typealias Responsible = @convention(c) (pid_t) -> pid_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return false }
        return unsafeBitCast(symbol, to: Responsible.self)(getpid()) == getpid()
    }

    /// Re-execs the current process disclaimed and exits with the child's status.
    /// Returns only in the child, or if disclaiming is unavailable.
    static func disclaimIfNeeded() {
        guard ProcessInfo.processInfo.environment[marker] == nil, !isOwnResponsibleProcess() else { return }
        typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, CBool) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim")
        else { return }
        let disclaim = unsafeBitCast(symbol, to: Disclaim.self)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        guard disclaim(&attr, true) == 0 else { return }

        // We ignore SIGINT/SIGTERM below; the child must start with the defaults.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { sigaddset(&defaults, sig) }
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var flags: Int16 = 0
        posix_spawnattr_getflags(&attr, &flags)
        posix_spawnattr_setflags(&attr, flags | Int16(POSIX_SPAWN_SETSIGDEF))

        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let argv: [UnsafeMutablePointer<CChar>?] = CommandLine.arguments.map { strdup($0) } + [nil]
        var env = ProcessInfo.processInfo.environment
        env[marker] = "1"
        // Never carry library injection into the process that holds the grants.
        for key in env.keys where key.hasPrefix("DYLD_") { env[key] = nil }
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]

        // The parent only waits and passes signals on, so `kill -INT <pid>` from a
        // script works too. The terminal's Ctrl-C reaches both (same process
        // group); the child treats the two copies as one stop request.
        signal(SIGINT, SIG_IGN)
        var pid: pid_t = 0
        let status = posix_spawn(&pid, path, nil, &attr, argv, envp)
        guard status == 0 else {
            signal(SIGINT, SIG_DFL)
            return
        }
        Responsibility.child = pid
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig) { received in
                if Responsibility.child > 0 { kill(Responsibility.child, received) }
            }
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
    enum Status { case authorized, denied, notDetermined, unknown }

    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static func status() -> Status {
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
        guard let handle, let symbol = dlsym(handle, "TCCAccessPreflight") else { return .unknown }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        case 2: return .notDetermined
        default: return .unknown
        }
    }

    static func request() async -> Bool {
        typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
        guard let handle, let symbol = dlsym(handle, "TCCAccessRequest") else { return false }
        let request = unsafeBitCast(symbol, to: Request.self)
        // Private API: do not trust it to call back exactly once.
        let once = NSLock()
        nonisolated(unsafe) var resumed = false
        return await withCheckedContinuation { continuation in
            request(service, nil) { granted in
                once.lock()
                defer { once.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: granted)
            }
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
        case .notDetermined, .unknown:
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
        case .notDetermined: system = "not asked yet"
        case .unknown: system = "unknown"
        }
        print("microphone:   \(mic)")
        print("system audio: \(system)")
    }
}
