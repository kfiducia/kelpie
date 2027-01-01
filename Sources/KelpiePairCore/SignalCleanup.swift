import Darwin
import Dispatch
import Foundation

/// Runs the cleanups (the bootstrap line and the socket go) when the helper is interrupted:
/// SIGINT (Ctrl-C), SIGTERM and SIGHUP (the terminal closed), then `exit`s with 128 + the
/// signal. The signals are caught on a dispatch queue, not in a signal handler, so a cleanup may
/// take the lock and edit the file.
public final class SignalCleanup: @unchecked Sendable {
    public static let signals = [SIGINT, SIGTERM, SIGHUP]

    private let lock = NSLock()
    /// Held while the cleanups run, so a normal exit waits for a signal's (they edit the file).
    private let running = NSLock()
    private var cleanups: [() -> Void] = []
    private var sources: [DispatchSourceSignal] = []
    private let queue = DispatchQueue(label: "kelpie-pair.signals")
    private let exit: @Sendable (Int32) -> Void

    /// `exit` runs after the cleanups; tests pass one that doesn't end the process.
    public init(exit: @escaping @Sendable (Int32) -> Void = { Darwin.exit(128 + $0) }) {
        self.exit = exit
        for sig in Self.signals {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { [weak self] in self?.fire(sig) }
            source.resume()
            sources.append(source)
        }
    }

    public func add(_ cleanup: @escaping () -> Void) {
        lock.withLock { cleanups.append(cleanup) }
    }

    /// Runs the cleanups now (a normal exit), once.
    public func runCleanups() {
        running.withLock {
            let list: [() -> Void] = lock.withLock {
                defer { cleanups = [] }
                return cleanups
            }
            list.forEach { $0() }
        }
    }

    func fire(_ sig: Int32) {
        runCleanups()
        exit(sig)
    }

    /// Stops catching the signals (their default action returns).
    public func uninstall() {
        sources.forEach { $0.cancel() }
        sources = []
        for sig in Self.signals { signal(sig, SIG_DFL) }
    }
}
