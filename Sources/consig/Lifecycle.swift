import Foundation

/// Ctrl-C, SIGTERM and SIGHUP (a closed terminal) all mean "stop and save".
/// A second request quits at once, but only if it comes more than half a second
/// after the first: `pkill consig` and the respawn parent's forwarding deliver
/// the same stop twice within milliseconds, and that must not skip the save.
enum Stop {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var first: Date?
    nonisolated(unsafe) private static var sources: [DispatchSourceSignal] = []

    static func install() {
        lock.lock(); defer { lock.unlock() }
        guard sources.isEmpty else { return }
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { request() }
            source.resume()
            sources.append(source)
        }
    }

    static var requested: Bool {
        lock.lock(); defer { lock.unlock() }
        return first != nil
    }

    private static func request() {
        lock.lock()
        if let first {
            lock.unlock()
            guard Date().timeIntervalSince(first) > 0.5 else { return }
            ChildProcesses.terminateAll()
            exit(130)
        }
        first = Date()
        lock.unlock()
    }

    /// Returns once a stop was requested, or when the calling task is cancelled.
    static func wait() async {
        while !requested, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// claude children run in their own process group, so a signal to consig does
/// not reach them. Tracked here so an early exit does not leave them running
/// (and spending) on their own.
enum ChildProcesses {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var running: Set<pid_t> = []

    static func add(_ pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        running.insert(pid)
    }

    static func remove(_ pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        running.remove(pid)
    }

    static func terminateAll() {
        lock.lock(); defer { lock.unlock() }
        for pid in running { kill(pid, SIGTERM) }
    }
}
