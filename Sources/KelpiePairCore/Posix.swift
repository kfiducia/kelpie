import Darwin
import Foundation

/// Why `kelpie-pair` won't go on, in words the person at the machine can act on.
public struct PairRefusal: Error, Equatable, CustomStringConvertible, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
    public var description: String { reason }
}

/// The few POSIX calls the helper makes, with EINTR handled and errors as `PairRefusal`.
enum Posix {
    static func message(_ what: String, _ code: Int32 = errno) -> String {
        "\(what): \(String(cString: strerror(code)))"
    }

    /// Everything from `offset` to the end of the file.
    static func pread(_ fd: Int32, from offset: off_t = 0) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var position = offset
        while true {
            let n = Darwin.pread(fd, &buffer, buffer.count, position)
            if n < 0 {
                if errno == EINTR { continue }
                throw PairRefusal(message("reading a file"))
            }
            if n == 0 { return data }
            data.append(buffer, count: n)
            position += off_t(n)
        }
    }

    static func pwrite(_ fd: Int32, _ data: Data, at offset: off_t) throws {
        var written = 0
        try data.withUnsafeBytes { raw in
            while written < raw.count {
                let n = Darwin.pwrite(fd, raw.baseAddress! + written, raw.count - written, offset + off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw PairRefusal(message("writing a file"))
                }
                written += n
            }
        }
    }

    /// Writes all of `data` (a socket, a pipe, or a file opened with `O_APPEND`).
    static func write(_ fd: Int32, _ data: Data) throws {
        var written = 0
        try data.withUnsafeBytes { raw in
            while written < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + written, raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw PairRefusal(message("writing"))
                }
                written += n
            }
        }
    }

    /// Up to `max` bytes; empty at end of file. nil on an error.
    static func read(_ fd: Int32, max: Int = 4096) -> Data? {
        var buffer = [UInt8](repeating: 0, count: max)
        while true {
            let n = Darwin.read(fd, &buffer, max)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            return Data(buffer[0..<n])
        }
    }

    /// Waits until `fd` is readable (or hung up) for at most `milliseconds`.
    static func waitReadable(_ fd: Int32, milliseconds: Int32) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let n = poll(&p, 1, milliseconds)
            if n < 0 && errno == EINTR { continue }
            return n > 0
        }
    }

    static func lstat(_ path: String) -> stat? {
        var st = stat()
        return Darwin.lstat(path, &st) == 0 ? st : nil
    }

    static func isDirectory(_ st: stat) -> Bool { st.st_mode & S_IFMT == S_IFDIR }
    static func isRegular(_ st: stat) -> Bool { st.st_mode & S_IFMT == S_IFREG }
    static func isSymlink(_ st: stat) -> Bool { st.st_mode & S_IFMT == S_IFLNK }
    static func isSocket(_ st: stat) -> Bool { st.st_mode & S_IFMT == S_IFSOCK }
    /// Writable by group or others.
    static func isShared(_ st: stat) -> Bool { st.st_mode & (S_IWGRP | S_IWOTH) != 0 }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        arc4random_buf(&bytes, count)
        return Data(bytes)
    }

    /// The login of `uid` from the password database.
    static func login(_ uid: uid_t = getuid()) -> String? {
        guard let pw = getpwuid(uid) else { return nil }
        return String(cString: pw.pointee.pw_name)
    }

    /// Runs `body` off the cooperative pool (it may block on a file descriptor).
    static func blocking<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: body()) }
        }
    }
}

/// Where the helper keeps its files. Everything is under the home directory sshd uses for the
/// login (the password database's, not `$HOME`), unless `KELPIE_PAIR_HOME` is set.
///
/// `KELPIE_PAIR_HOME` is for tests only: the unit tests and the local-sshd harness point the
/// helper and `accept` at a temporary home so they never touch the real `~/.ssh`. It counts only
/// together with `KELPIE_PAIR_TEST=1`; otherwise nothing changes.
public struct PairPaths: Equatable, Sendable {
    public static let homeOverride = "KELPIE_PAIR_HOME"
    public static let testFlag = "KELPIE_PAIR_TEST"

    public let home: String

    public init(home: String) { self.home = home }

    /// `KELPIE_PAIR_HOME` when set with `KELPIE_PAIR_TEST=1` (test-only), else the login's home
    /// directory.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> PairPaths {
        if environment[testFlag] == "1", let home = environment[homeOverride], home.hasPrefix("/") {
            return PairPaths(home: home)
        }
        if let pw = getpwuid(getuid()) { return PairPaths(home: String(cString: pw.pointee.pw_dir)) }
        return PairPaths(home: NSHomeDirectory())
    }

    public var sshDir: String { home + "/.ssh" }
    public var authorizedKeys: String { sshDir + "/authorized_keys" }
    public var backup: String { sshDir + "/authorized_keys.kelpie-backup" }
    /// Shared with `Discovery.authorizeScript`: macOS has no `flock(1)`, so the lock is a directory.
    public var lockDir: String { sshDir + "/.kelpie-lock.d" }
    public var socketDir: String { home + "/.local/state/kelpie/pair" }
    public func socket(id: String) -> String { socketDir + "/" + id + ".sock" }
}
