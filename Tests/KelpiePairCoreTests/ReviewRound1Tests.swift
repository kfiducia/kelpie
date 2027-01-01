import Darwin
import Foundation
import HerdrKit
import Testing
@testable import KelpiePairCore

/// Cases from review round 1 of phase 1a, one per finding.
@Suite struct ReviewRound1Tests {
    // 1. The hc check runs in sshd's environment, not the terminal's.

    @Test func theHCCheckDoesNotInheritTheTerminalsPath() throws {
        let home = try TempHome()
        let bin = home.path + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: false)
        try "#!/bin/sh\n".write(toFile: bin + "/hc", atomically: false, encoding: .utf8)
        chmod(bin + "/hc", 0o755)
        // A login shell whose profile sets no PATH: it finds whatever PATH it was given.
        let shell = home.path + "/inheriting-shell"
        try "#!/bin/sh\n[ \"$1\" = -lc ] || exit 9\neval \"$2\"\n".write(toFile: shell, atomically: false, encoding: .utf8)
        chmod(shell, 0o755)
        // A terminal whose ~/.zshrc put hc on PATH would pass...
        #expect(try Preflight.findHC(shell: shell, environment: ["PATH": bin + ":/usr/bin:/bin"]) == bin + "/hc")
        // ...but sshd's session doesn't have that PATH, and that is what the check now uses.
        #expect(throws: PairRefusal.self) { try Preflight.findHC(shell: shell) }

        var preflight = Preflight(paths: home.paths)
        preflight.shell = shell
        #expect(throws: PairRefusal.self, "Preflight.run uses sshd's environment too") { try preflight.run() }
    }

    @Test func theLoginEnvironmentIsSSHDs() {
        let env = Preflight.loginEnvironment()
        #expect(Set(env.keys) == ["HOME", "USER", "LOGNAME", "SHELL", "PATH"])
        #expect(env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(env["USER"] == Posix.login())
        #expect(env["SHELL"] == Preflight.loginShell())
    }

    // 2. Anything but a directory at the lock's path is refused at once.

    @Test func authorizeScriptGivesUpOnAFileAtTheLockPath() throws {
        for kind in ["file", "dangling symlink"] {
            let home = try TempHome()
            if kind == "file" {
                try "".write(toFile: home.paths.lockDir, atomically: false, encoding: .utf8)
            } else {
                symlink(home.path + "/nowhere", home.paths.lockDir)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", Discovery.authorizeScript]
            p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "HERDR_HOST_KEY_FILE": "/nonexistent"]
            let stdin = Pipe()
            p.standardInput = stdin
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            let start = Date()
            try p.run()
            stdin.fileHandleForWriting.write(Data((Discovery.restrictedLine(TestKeys.p384Line()) + "\n").utf8))
            try stdin.fileHandleForWriting.close()
            #expect(eventually(5) { !p.isRunning }, "\(kind): it gave up instead of looping")
            if p.isRunning { p.terminate() }
            p.waitUntilExit()
            #expect(p.terminationStatus == 4, "\(kind)")
            #expect(Date().timeIntervalSince(start) < 3)
            #expect(home.read().isEmpty)
        }
    }

    @Test func theSwiftLockGivesUpOnAFileAtItsPath() throws {
        let home = try TempHome()
        try "".write(toFile: home.paths.lockDir, atomically: false, encoding: .utf8)
        let start = Date()
        #expect(throws: PairRefusal.self) { try KeyFileLock(path: home.paths.lockDir).withLock {} }
        #expect(Date().timeIntervalSince(start) < 1)
    }

    // 3. A lock is cleared only if it is still the stale one, and released only by its holder.

    @Test func aLockRetakenMeanwhileIsNotCleared() throws {
        let home = try TempHome()
        let lock = KeyFileLock(path: home.paths.lockDir)
        mkdir(home.paths.lockDir, 0o700)
        // Judged stale as held by a dead 999999; by the time of the clear, a live holder (us) has it.
        try "\(getpid())\n".write(toFile: home.paths.lockDir + "/pid", atomically: false, encoding: .utf8)
        try lock.clear(judged: 999_999)
        #expect(lock.holderPID() == getpid(), "the new holder's lock stays")
        try lock.clear(judged: getpid())
        #expect(Posix.lstat(home.paths.lockDir) == nil)
    }

    @Test func aHolderReleasesOnlyItsOwnLock() throws {
        let home = try TempHome()
        let lock = KeyFileLock(path: home.paths.lockDir)
        try lock.acquire()
        // Someone cleared ours as stale and took it; their pid is in the file now.
        try "1\n".write(toFile: home.paths.lockDir + "/pid", atomically: false, encoding: .utf8)
        lock.release()
        #expect(lock.holderPID() == 1, "not ours, so left alone")
        try "\(getpid())\n".write(toFile: home.paths.lockDir + "/pid", atomically: false, encoding: .utf8)
        lock.release()
        #expect(Posix.lstat(home.paths.lockDir) == nil)
    }

    // 4. A tailnet name this Mac can't reach goes with the tailnet IP Tailscale SSH answered on.

    @Test func anUnreadableTailnetNameIsDroppedWithItsTailscaleSSHAddress() {
        let banners = ["100.101.102.103": "SSH-2.0-Tailscale"]
        let (kept, dropped) = TailscaleSSHCheck.filter(["studio.example.ts.net", "100.101.102.103", "192.0.2.17"], port: 22,
                                                       banner: { host, _ in banners[host] })
        #expect(kept == ["192.0.2.17"])
        #expect(dropped == ["studio.example.ts.net", "100.101.102.103"])
        // Without Tailscale SSH on the IP, an unreadable name stays (it may simply not resolve here).
        let quiet = TailscaleSSHCheck.filter(["studio.example.ts.net", "100.101.102.103"], port: 22,
                                             banner: { host, _ in host == "100.101.102.103" ? "SSH-2.0-OpenSSH_10.5" : nil })
        #expect(quiet.kept == ["studio.example.ts.net", "100.101.102.103"])
    }

    // 5. A child that ignores SIGTERM can't hold the helper.

    @Test func aChildIgnoringSIGTERMIsKilled() throws {
        let start = Date()
        #expect(Shell.run("/bin/sh", ["-c", "trap '' TERM; sleep 30"], environment: nil, timeout: 0.5) == nil)
        #expect(Date().timeIntervalSince(start) < 6)
    }

    @Test func aBackgroundProcessHoldingStdoutDoesNotHoldTheHelper() throws {
        let start = Date()
        _ = Shell.run("/bin/sh", ["-c", "sleep 30 & echo hi"], environment: nil, timeout: 10)
        #expect(Date().timeIntervalSince(start) < 6)
    }

    // 6. If the line can't be removed on the first connection, the pairing ends with an error.

    @Test func aFailedRemovalOnTheFirstConnectionEndsThePairing() async throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        defer {
            chmod(home.authorizedKeys, 0o600)
            pairing.cleanup()
        }
        pairing.markShown()
        // Now the file can't be rewritten: the mode check refuses it.
        chmod(home.authorizedKeys, 0o666)
        let confirmer = ScriptedConfirmer([.phone])
        let serving = Task { await pairing.serve(confirmer: confirmer) }
        let run = AcceptRun(id: pairing.bootstrap.id, home: home)
        run.send("KELPIE-PAIR-OFFER 1\nkey \(TestKeys.p384Line())\nend\n")
        #expect(run.line() == "KELPIE-PAIR-ERR declined")
        let outcome = await serving.value
        guard case .failed(let reason) = outcome else { Issue.record("got \(outcome)"); return }
        #expect(reason.contains("Couldn't remove the one-time key"))
        #expect(reason.contains(BootstrapLine.expiryTime(pairing.bootstrap.expires) + "Z"))
        #expect(pairing.lineRemovalError == reason)
        #expect(confirmer.asked.isEmpty, "never reached the person")
        // A second connection is still turned away.
        let late = AcceptRun(id: pairing.bootstrap.id, home: home)
        late.send("PROBE\n")
        #expect(late.line() == "KELPIE-PAIR-ERR used")
    }

    // 7. A rename-replacing writer that brings the removed line back gets a second pass.

    @Test func aRemovedLineBroughtBackByARenameIsRemovedAgain() throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 KEEP one\nssh-ed25519 GONE two\n")
        var keys = AuthorizedKeys(paths: home.paths)
        let path = home.authorizedKeys
        let once = Flag()
        keys.seams.afterRewrite = {
            guard !once.isSet else { return }
            once.set()
            // An editor saving a copy it read before our removal: temp file, then rename.
            let tmp = path + ".tmp"
            try? "ssh-ed25519 KEEP one\nssh-ed25519 GONE two\nssh-ed25519 EDITOR three\n".write(toFile: tmp, atomically: false, encoding: .utf8)
            chmod(tmp, 0o600)
            rename(tmp, path)
        }
        let removal = try keys.remove(exactly: ["ssh-ed25519 GONE two"])
        #expect(removal.stillPresent.isEmpty)
        #expect(home.lines() == ["ssh-ed25519 KEEP one", "ssh-ed25519 EDITOR three"])
    }

    // 9. Nits.

    @Test func aMalformedHostKeyIsRefusedNotACrash() throws {
        let home = try TempHome()
        #expect(throws: PairRefusal.self) { try Pairing.start(.test(home, hostKey: "ssh-ed25519")) }
        #expect(throws: PairRefusal.self) { try Pairing.start(.test(home, hostKey: "ecdsa-sha2-nistp256 AAAA")) }
    }

    @Test func theHomeOverrideNeedsTheTestFlag() {
        #expect(PairPaths.resolve(environment: [PairPaths.homeOverride: "/tmp/x"]).home != "/tmp/x")
        #expect(PairPaths.resolve(environment: [PairPaths.homeOverride: "/tmp/x", PairPaths.testFlag: "1"]).home == "/tmp/x")
        #expect(PairPaths.resolve(environment: [PairPaths.homeOverride: "relative", PairPaths.testFlag: "1"]).home != "relative")
    }
}
