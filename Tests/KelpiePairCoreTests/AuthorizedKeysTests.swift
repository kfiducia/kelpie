import Darwin
import Foundation
import HerdrKit
import Testing
@testable import KelpiePairCore

@Suite struct AuthorizedKeysTests {
    // MARK: Pre-flight of the files

    @Test func aSymlinkedSSHDirectoryIsRefused() throws {
        let home = try TempHome()
        let elsewhere = try TempHome()
        try FileManager.default.removeItem(atPath: home.paths.sshDir)
        symlink(elsewhere.paths.sshDir, home.paths.sshDir)
        #expect(throws: PairRefusal("~/.ssh is a symlink; add the key by hand")) {
            try AuthorizedKeys(paths: home.paths).check()
        }
        #expect(throws: PairRefusal.self) { try AuthorizedKeys(paths: home.paths).append([TestKeys.p384Line()]) }
        #expect(elsewhere.read().isEmpty, "nothing was written through the link")
    }

    @Test func aSymlinkedAuthorizedKeysIsRefused() throws {
        let home = try TempHome()
        let target = home.path + "/target"
        try "".write(toFile: target, atomically: false, encoding: .utf8)
        symlink(target, home.authorizedKeys)
        #expect(throws: PairRefusal("authorized_keys is a symlink; add the key by hand")) {
            try AuthorizedKeys(paths: home.paths).append([TestKeys.p384Line()])
        }
        #expect(throws: PairRefusal.self) { try AuthorizedKeys(paths: home.paths).remove(where: { _ in true }) }
        #expect(try String(contentsOfFile: target, encoding: .utf8).isEmpty)
    }

    @Test func sharedWritableModesAreRefused() throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 AAAA someone\n", mode: 0o664)
        #expect(throws: PairRefusal.self) { try AuthorizedKeys(paths: home.paths).check() }
        chmod(home.authorizedKeys, 0o600)
        try AuthorizedKeys(paths: home.paths).check()

        chmod(home.paths.sshDir, 0o770)
        #expect(throws: PairRefusal.self) { try AuthorizedKeys(paths: home.paths).check() }
        chmod(home.paths.sshDir, 0o700)

        chmod(home.path, 0o777)
        defer { chmod(home.path, 0o700) }
        #expect(throws: PairRefusal.self) { try AuthorizedKeys(paths: home.paths).check() }
    }

    @Test func filesOwnedBySomeoneElseAreRefused() throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 AAAA someone\n")
        // Not root, so the files can't change hands: ask for another owner instead.
        let other = AuthorizedKeys(paths: home.paths, uid: getuid() + 1)
        #expect(throws: PairRefusal.self) { try other.check() }
    }

    @Test func aMissingSSHDirectoryIsCreatedPrivate() throws {
        let home = try TempHome()
        try FileManager.default.removeItem(atPath: home.paths.sshDir)
        try AuthorizedKeys(paths: home.paths).append([TestKeys.p384Line()])
        let st = try #require(Posix.lstat(home.paths.sshDir))
        #expect(st.st_mode & 0o777 == 0o700)
        #expect(home.lines().count == 1)
    }

    // MARK: Appending

    @Test func aMissingFinalNewlineIsFixed() throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 KEEP someone@else")
        let line = TestKeys.p384Line()
        try AuthorizedKeys(paths: home.paths).append([line])
        #expect(home.lines() == ["ssh-ed25519 KEEP someone@else", line])
        #expect(home.read().hasSuffix("\n"))
    }

    @Test func duplicateBlobsAreSkippedWhateverTheOptionsOrComment() throws {
        let home = try TempHome()
        let line = TestKeys.p384Line(comment: "kelpie-old-name")
        let fields = line.split(separator: " ")
        try home.write(Discovery.restrictedLine(line) + "\n")
        let keys = AuthorizedKeys(paths: home.paths)
        let added = try keys.append([Discovery.restrictedLine("\(fields[0]) \(fields[1]) kelpie-new-name"),
                                     "from=\"192.0.2.1\" \(fields[0]) \(fields[1]) other"])
        #expect(added.isEmpty)
        #expect(home.lines().count == 1)
        // A key that is only mentioned in a comment line doesn't count as there.
        try home.write("# \(fields[0]) \(fields[1])\n")
        #expect(try keys.append([line]).count == 1)
        // Two copies of one key in one call: the second is skipped.
        let fresh = TestKeys.p384Line()
        #expect(try keys.append([fresh, fresh]) == [fresh])
    }

    @Test func appendedFileEndsPrivate() throws {
        let home = try TempHome()
        try home.write("", mode: 0o644)
        try AuthorizedKeys(paths: home.paths).append([TestKeys.p384Line()])
        let st = try #require(Posix.lstat(home.authorizedKeys))
        #expect(st.st_mode & 0o777 == 0o600)
    }

    @Test func keyOfALine() {
        #expect(AuthorizedKeys.key(of: "restrict,command=\"exec $SHELL -lc 'exec hc connect'\" ecdsa-sha2-nistp384 AB+/= kelpie-x")
            == "ecdsa-sha2-nistp384 AB+/=")
        #expect(AuthorizedKeys.key(of: "ssh-ed25519 AAAA") == "ssh-ed25519 AAAA")
        #expect(AuthorizedKeys.key(of: "  # ssh-ed25519 AAAA") == nil)
        #expect(AuthorizedKeys.key(of: "command=\"ssh-ed25519 x\" sk-ssh-ed25519@openssh.com AAAA c") == "sk-ssh-ed25519@openssh.com AAAA")
        #expect(AuthorizedKeys.key(of: "nothing here") == nil)
    }

    // MARK: Removing in place

    @Test func removalKeepsTheInodeAndModeAndWritesABackup() throws {
        let home = try TempHome()
        let original = "ssh-ed25519 KEEP one\nssh-ed25519 GONE two\n# a comment\nssh-ed25519 KEEP three"
        try home.write(original, mode: 0o640)
        let before = try #require(Posix.lstat(home.authorizedKeys))

        let removal = try AuthorizedKeys(paths: home.paths).remove(exactly: ["ssh-ed25519 GONE two"])
        #expect(removal.removed == ["ssh-ed25519 GONE two"])
        #expect(removal.restored.isEmpty)
        #expect(home.read() == "ssh-ed25519 KEEP one\n# a comment\nssh-ed25519 KEEP three", "bytes kept exactly, last newline too")
        let after = try #require(Posix.lstat(home.authorizedKeys))
        #expect(after.st_ino == before.st_ino)
        #expect(after.st_mode & 0o777 == 0o640)

        let backup = try String(contentsOfFile: home.paths.backup, encoding: .utf8)
        #expect(backup == original)
        let st = try #require(Posix.lstat(home.paths.backup))
        #expect(st.st_mode & 0o777 == 0o600)
    }

    @Test func nothingIsWrittenWhenNoLineMatches() throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 KEEP one\n")
        let before = try #require(Posix.lstat(home.authorizedKeys))
        let removal = try AuthorizedKeys(paths: home.paths).remove(exactly: ["ssh-ed25519 OTHER"])
        #expect(removal.removed.isEmpty)
        #expect(Posix.lstat(home.paths.backup) == nil, "no backup either")
        let after = try #require(Posix.lstat(home.authorizedKeys))
        #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
    }

    @Test func aLineAppendedWithoutTheLockDuringARewriteIsKept() throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 KEEP one\nssh-ed25519 GONE two\n")
        var keys = AuthorizedKeys(paths: home.paths)
        let path = home.authorizedKeys
        let once = Flag()
        // Another writer, `>>` with no lock, between the read and the truncate.
        keys.seams.afterBackup = {
            guard !once.isSet else { return }
            once.set()
            let fd = open(path, O_WRONLY | O_APPEND)
            _ = "ssh-ed25519 RACED three\n".withCString { write(fd, $0, strlen($0)) }
            close(fd)
        }
        try keys.remove(exactly: ["ssh-ed25519 GONE two"])
        #expect(home.lines() == ["ssh-ed25519 KEEP one", "ssh-ed25519 RACED three"])
    }

    @Test func linesLostToAnotherRewriterAreRestored() throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 KEEP one\nssh-ed25519 GONE two\nssh-ed25519 KEEP three\n")
        var keys = AuthorizedKeys(paths: home.paths)
        let path = home.authorizedKeys
        // Another writer that read the file earlier rewrites it whole, without the lock and on a
        // new inode, losing a line we kept.
        keys.seams.afterRewrite = {
            unlink(path)
            try? "ssh-ed25519 KEEP one\nssh-ed25519 THEIRS four\n".write(toFile: path, atomically: false, encoding: .utf8)
            chmod(path, 0o600)
        }
        let removal = try keys.remove(exactly: ["ssh-ed25519 GONE two"])
        #expect(removal.restored == ["ssh-ed25519 KEEP three"])
        #expect(home.lines() == ["ssh-ed25519 KEEP one", "ssh-ed25519 THEIRS four", "ssh-ed25519 KEEP three"])
    }

    // MARK: The lock

    @Test func theLockWaitsForItsHolder() throws {
        let home = try TempHome()
        let lock = KeyFileLock(path: home.paths.lockDir)
        try lock.acquire()
        let released = Flag()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            released.set()
            lock.release()
        }
        try lock.withLock { #expect(released.isSet, "the second taker waited for the first") }
        #expect(Posix.lstat(home.paths.lockDir) == nil)
    }

    @Test func aLockWhoseHolderDiedIsCleared() throws {
        let home = try TempHome()
        mkdir(home.paths.lockDir, 0o700)
        // A pid that isn't running: a child that has exited and been reaped.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try p.run()
        p.waitUntilExit()
        try "\(p.processIdentifier)\n".write(toFile: home.paths.lockDir + "/pid", atomically: false, encoding: .utf8)
        let start = Date()
        try KeyFileLock(path: home.paths.lockDir).withLock {}
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test func aLockHeldTooLongIsBroken() throws {
        let home = try TempHome()
        mkdir(home.paths.lockDir, 0o700)
        // No pid file: the holder died between mkdir and writing it.
        let start = Date()
        try KeyFileLock(path: home.paths.lockDir, staleAfter: 0.3).withLock {}
        #expect(Date().timeIntervalSince(start) >= 0.3)
    }

    @Test func aLiveHoldersLockIsNotBrokenEarly() throws {
        let home = try TempHome()
        mkdir(home.paths.lockDir, 0o700)
        try "\(getpid())\n".write(toFile: home.paths.lockDir + "/pid", atomically: false, encoding: .utf8)
        let lock = KeyFileLock(path: home.paths.lockDir, staleAfter: 0.5)
        #expect(!lock.holderIsGone())
        let start = Date()
        try lock.withLock {}
        #expect(Date().timeIntervalSince(start) >= 0.5)
    }

    /// `authorizeScript` (the core's path for adding a phone) takes the same lock.
    @Test func authorizeScriptTakesTheSameLock() throws {
        let home = try TempHome()
        let lock = KeyFileLock(path: home.paths.lockDir)
        try lock.acquire()
        let released = Flag()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
            released.set()
            lock.release()
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", Discovery.authorizeScript]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "HERDR_HOST_KEY_FILE": "/nonexistent"]
        let stdin = Pipe()
        p.standardInput = stdin
        p.standardOutput = Pipe()
        try p.run()
        stdin.fileHandleForWriting.write(Data((Discovery.restrictedLine(TestKeys.p384Line()) + "\n").utf8))
        try stdin.fileHandleForWriting.close()
        let wroteWhileLocked = eventually(1) { !home.read().isEmpty }
        #expect(!wroteWhileLocked, "it waited while the helper held the lock")
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        #expect(released.isSet)
        #expect(home.lines().count == 1)
        #expect(Posix.lstat(home.paths.lockDir) == nil, "and let it go")
    }

    @Test func authorizeScriptClearsALockWhoseHolderDied() throws {
        let home = try TempHome()
        mkdir(home.paths.lockDir, 0o700)
        let dead = Process()
        dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try dead.run()
        dead.waitUntilExit()
        try "\(dead.processIdentifier)\n".write(toFile: home.paths.lockDir + "/pid", atomically: false, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", Discovery.authorizeScript]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "HERDR_HOST_KEY_FILE": "/nonexistent"]
        let stdin = Pipe()
        p.standardInput = stdin
        p.standardOutput = Pipe()
        try p.run()
        stdin.fileHandleForWriting.write(Data((Discovery.restrictedLine(TestKeys.p384Line()) + "\n").utf8))
        try stdin.fileHandleForWriting.close()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        #expect(home.lines().count == 1)
        #expect(Posix.lstat(home.paths.lockDir) == nil)
    }
}
