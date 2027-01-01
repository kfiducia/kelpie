import Darwin
import Foundation

/// The lock around every change to `authorized_keys`: a directory, `~/.ssh/.kelpie-lock.d`,
/// because `mkdir` is atomic and POSIX sh can take it too (macOS has no `flock(1)`).
/// `Discovery.authorizeScript` takes the same lock with the same rule.
///
/// The holder writes its pid to `<lock>/pid`. A lock is stale, and the waiter clears it, when
///  - its `pid` file names a process that no longer exists, or
///  - the waiter has waited `staleAfter` (10 s) on the same holder.
/// Nobody holds it for longer than a few file operations (never while waiting on a person or a
/// socket), so 10 s means its holder died between `mkdir` and writing its pid, or is stuck.
/// A stale lock is cleared only if its pid file still names the holder judged stale (another
/// waiter may have cleared it and someone taken it afresh), and a holder releases the lock only
/// while the pid file names it. Anything but a directory at the path is refused at once.
public struct KeyFileLock: Sendable {
    public static let staleAfter: TimeInterval = 10

    let path: String
    let staleAfter: TimeInterval

    public init(path: String, staleAfter: TimeInterval = KeyFileLock.staleAfter) {
        self.path = path
        self.staleAfter = staleAfter
    }

    public func withLock<T>(_ body: () throws -> T) throws -> T {
        try acquire()
        defer { release() }
        return try body()
    }

    func acquire() throws {
        var waitedSince = Date()
        var lastHolder: Int32?
        while true {
            if mkdir(path, 0o700) == 0 {
                // A lock without our pid in it could never be released by us (`release` checks
                // the pid): give it back and say so rather than leave it for others to wait on.
                let pid = Data("\(getpid())\n".utf8)
                let fd = open(path + "/pid", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else {
                    let failure = Posix.message("Can't write the lock's pid file \(path)/pid")
                    rmdir(path)
                    throw PairRefusal(failure)
                }
                let written = (try? Posix.write(fd, pid)) != nil
                close(fd)
                guard written else {
                    unlink(path + "/pid")
                    rmdir(path)
                    throw PairRefusal("Can't write the lock's pid file \(path)/pid")
                }
                return
            }
            guard errno == EEXIST else {
                throw PairRefusal(Posix.message("Can't take the lock \(path)"))
            }
            if let st = Posix.lstat(path), !Posix.isDirectory(st) {
                throw PairRefusal("\(path) isn't a directory; remove it by hand")
            }
            let holder = holderPID()
            if holder != lastHolder {
                // Someone else took it meanwhile: the 10 s count starts again for them.
                lastHolder = holder
                waitedSince = Date()
            }
            if holder.map(Self.isGone) == true || Date().timeIntervalSince(waitedSince) >= staleAfter {
                try clear(judged: holder)
                waitedSince = Date()
                continue
            }
            usleep(50_000)
        }
    }

    /// Lets the lock go, only if it is still ours: a holder that was stuck past 10 s may have
    /// had its lock cleared and taken by someone else, whose lock it must not remove.
    func release() {
        guard holderPID() == getpid() else { return }
        unlink(path + "/pid")
        rmdir(path)
    }

    /// The pid in the lock's `pid` file; nil if missing or unreadable (the holder may not have
    /// written it yet).
    func holderPID() -> Int32? {
        guard let text = try? String(contentsOfFile: path + "/pid", encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        return pid
    }

    /// Its pid file names a process that isn't running.
    func holderIsGone() -> Bool { holderPID().map(Self.isGone) ?? false }

    /// ESRCH: gone. EPERM: the pid now belongs to another user, so it isn't the holder (only
    /// this user writes in ~/.ssh) and the holder is gone too.
    static func isGone(_ pid: Int32) -> Bool { kill(pid, 0) != 0 }

    /// Clears the lock judged stale, but only if it is still that one: when its pid file no
    /// longer says `judged`, another waiter cleared it and someone took it afresh, so leave it.
    /// (A sliver remains between this check and the removal; the rewrite's re-read check covers
    /// what that could lose.)
    func clear(judged: Int32?) throws {
        guard let st = Posix.lstat(path) else { return }
        guard Posix.isDirectory(st) else {
            throw PairRefusal("\(path) isn't a directory; remove it by hand")
        }
        guard holderPID() == judged else { return }
        unlink(path + "/pid")
        if rmdir(path) != 0 && errno != ENOENT {
            // Only a pid file in it: someone took the lock in between. Anything else isn't ours.
            let left = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            guard left.allSatisfy({ $0 == "pid" }) else {
                throw PairRefusal("Can't clear the stale lock \(path); remove it by hand")
            }
        }
    }
}
