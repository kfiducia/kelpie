import Darwin
import Foundation
import HerdrKit
import Testing
@testable import KelpiePairCore

@Suite struct KeyListTests {
    /// A phone line exactly as every enrolling path writes it.
    static func phoneLine(_ comment: String = "kelpie-test-phone") -> String {
        Discovery.restrictedLine(TestKeys.p384Line(comment: comment))
    }

    static func fingerprint(of line: String) -> String { KeyList.phone(line)!.fingerprint }

    /// Runs a subcommand in the temp home, collecting what it prints.
    static func run(_ args: [String], _ home: TempHome, answer: Bool? = nil, now: Int = Int(Date().timeIntervalSince1970))
        -> (status: Int32, out: String, err: String, asked: Bool) {
        var out = "", err = "", asked = false
        let status = KeyCommands.run(args, environment: home.environment, now: now,
                                     confirm: { _ in asked = true; return answer ?? false },
                                     output: { out += $0 }, errors: { err += $0 })
        return (status, out, err, asked)
    }

    // MARK: Parsing

    @Test func aPhoneLineIsListedWithFingerprintNameAndType() throws {
        let line = Self.phoneLine()
        let phone = try #require(KeyList.phone(line))
        #expect(phone.type == "ecdsa-sha2-nistp384")
        #expect(phone.name == "kelpie-test-phone")
        #expect(phone.line == line)
        #expect(phone.fingerprint.hasPrefix("SHA256:") && phone.fingerprint.count == 7 + 43)

        let hybrid = try #require(KeyList.phone(Discovery.restrictedLine(try TestKeys.hybridLine())))
        #expect(hybrid.type == MLDSA44Ed25519Key.algorithm)
    }

    @Test func theFingerprintIsSSHKeygens() throws {
        // A key generated for this test; `ssh-keygen -lf` printed this fingerprint for it.
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFh+BDziT2CxOatQGAuzJ0/twOekPuJBb/jp0muk0DR3"
        #expect(KeyList.fingerprint(ofKey: key) == "SHA256:JeWksyjilRJIvgPKtU+gXxnZi6ynEsue8xCCEIqWaTE")
    }

    @Test func aHandAddedLineWithSpacesInTheNameCounts() {
        let line = Self.phoneLine("kelpie-Test Phone 2")
        #expect(KeyList.phone(line)?.name == "kelpie-Test Phone 2")
    }

    @Test func nearMissesAreNotPhones() throws {
        let bare = TestKeys.p384Line()
        let parts = bare.split(separator: " ").map(String.init)
        let prefix = Discovery.forcedCommandPrefix
        let nearMisses = [
            bare,                                                             // no options
            prefix + parts[0] + " " + parts[1] + " someone@laptop",           // not a kelpie- comment
            prefix + parts[0] + " " + parts[1] + " kelpie-",                  // empty name
            prefix + parts[0] + " " + parts[1],                               // no comment
            "no-pty," + prefix + bare,                                        // extra option in front
            prefix.replacingOccurrences(of: "restrict,", with: "") + bare,    // options not exactly the prefix
            prefix.replacingOccurrences(of: "hc connect", with: "sh") + bare, // another command
            prefix + " " + bare,                                              // two spaces
            prefix + bare + " ",                                              // trailing space
            prefix + bare + "\u{1B}[2J",                                      // control character in the name
            prefix + "ssh-ed25519 " + parts[1] + " kelpie-x",                 // type doesn't match the blob
            prefix + parts[0] + " " + parts[1].dropLast(4) + " kelpie-x",     // truncated base64
            prefix + parts[0] + " !!!! kelpie-x",                             // not base64
            "# " + prefix + bare,                                             // a comment line
        ]
        for line in nearMisses {
            #expect(KeyList.phone(line) == nil, "\(line.debugDescription)")
        }
    }

    @Test func liveBootstrapsAreListedApartAndExpiredOnesNot() throws {
        let now = 1_900_000_000
        let live = try Bootstrap.mint(now: now).line(helperPath: "/usr/local/bin/kelpie-pair", from: nil)
        let old = try Bootstrap.mint(now: now - 500).line(helperPath: "/usr/local/bin/kelpie-pair", from: nil)
        let phone = Self.phoneLine()
        let listing = KeyList.parse(Data([phone, live, old, "ssh-ed25519 AAAA someone"].joined(separator: "\n").utf8), now: now)
        #expect(listing.phones.map(\.line) == [phone])
        #expect(listing.bootstraps.map(\.line) == [live])
        #expect(listing.bootstraps.first?.expires == now + Bootstrap.lifetime)
        #expect(KeyList.phone(live) == nil)
    }

    // MARK: Selection

    @Test func selectionIsExactOnTheFingerprint() throws {
        let a = Self.phoneLine("kelpie-a"), b = Self.phoneLine("kelpie-b")
        let listing = KeyList.parse(Data([a, b].joined(separator: "\n").utf8))
        let fa = Self.fingerprint(of: a)
        #expect(try KeyList.select(fa, in: listing).map(\.line) == [a])
        #expect(try KeyList.select(String(fa.dropFirst(7)), in: listing).map(\.line) == [a], "bare form")
        #expect(throws: PairRefusal.self) { try KeyList.select(String(fa.dropLast()), in: listing) }
        let otherLast = fa.hasSuffix("A") ? "B" : "A"
        #expect(throws: PairRefusal.self) { try KeyList.select(String(fa.dropLast()) + otherLast, in: listing) }
        #expect(throws: PairRefusal.self) { try KeyList.select(fa.lowercased(), in: listing) }
        #expect(throws: PairRefusal.self) { try KeyList.select("", in: listing) }
    }

    @Test func theSameKeyOnTwoLinesIsSelectedTwice() throws {
        let bare = TestKeys.p384Line(comment: "kelpie-a")
        let parts = bare.split(separator: " ")
        let a = Discovery.restrictedLine(bare)
        let b = Discovery.restrictedLine(parts[0] + " " + parts[1] + " kelpie-renamed")
        let listing = KeyList.parse(Data([a, b].joined(separator: "\n").utf8))
        #expect(try KeyList.select(Self.fingerprint(of: a), in: listing).map(\.line) == [a, b])
    }

    @Test func aKeyOnANonKelpieLineIsRefusedWithTheReason() throws {
        let bare = TestKeys.p384Line(comment: "kelpie-a")
        let parts = bare.split(separator: " ")
        let other = String(parts[0] + " " + parts[1] + " someone@laptop")
        let listing = KeyList.parse(Data(other.utf8))
        let fp = try #require(KeyList.fingerprint(ofKey: String(parts[0] + " " + parts[1])))
        #expect(throws: PairRefusal.self) { try KeyList.select(fp, in: listing) }
        do { _ = try KeyList.select(fp, in: listing) } catch {
            #expect("\(error)".contains("isn't on a Kelpie phone line"))
        }
    }

    // MARK: The commands, on a temp home

    @Test func listIsReadOnly() throws {
        let home = try TempHome()
        let text = "ssh-ed25519 AAAA someone\n" + Self.phoneLine() + "\n"
        try home.write(text)
        let before = try #require(Posix.lstat(home.authorizedKeys))
        let result = Self.run(["list"], home)
        #expect(result.status == 0)
        #expect(result.out.contains("kelpie-test-phone"))
        #expect(result.out.contains(Self.fingerprint(of: Self.phoneLineIn(home))))
        #expect(!result.out.contains("someone"))
        #expect(home.read() == text)
        let after = try #require(Posix.lstat(home.authorizedKeys))
        #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
        #expect(Posix.lstat(home.paths.backup) == nil)
        #expect(Posix.lstat(home.paths.lockDir) == nil)
    }

    static func phoneLineIn(_ home: TempHome) -> String { home.lines().first { KeyList.phone($0) != nil }! }

    @Test func listWithNoFileSaysSo() throws {
        let home = try TempHome()
        let result = Self.run(["list"], home)
        #expect(result.status == 0)
        #expect(result.out.contains("No phone keys"))
        #expect(Posix.lstat(home.authorizedKeys) == nil)
    }

    @Test func revokeRemovesExactlyThatLineInPlace() throws {
        let home = try TempHome()
        let keep = Self.phoneLine("kelpie-keep"), drop = Self.phoneLine("kelpie-drop")
        let parts = drop.dropFirst(Discovery.forcedCommandPrefix.count).split(separator: " ")
        // The same key on a line that isn't a phone line: never touched.
        let sameKeyElsewhere = "no-pty " + parts[0] + " " + parts[1] + " kelpie-drop"
        let text = ["# my keys", "ssh-ed25519 AAAA someone", keep, drop, sameKeyElsewhere, "no newline at end"].joined(separator: "\n")
        try home.write(text, mode: 0o600)
        let before = try #require(Posix.lstat(home.authorizedKeys))

        let result = Self.run(["revoke", Self.fingerprint(of: drop)], home, answer: true)
        #expect(result.asked)
        #expect(result.out.contains("4: " + drop), "it shows the line before asking")
        // The same key stays on line 5, which isn't kelpie-pair's: said before asking, and not a success.
        #expect(result.out.contains("Warning: The same key is also on line 5"))
        #expect(result.status == 1)
        #expect(result.err.contains("Not revoked") && result.err.contains("also on line 4"), "line 5 became line 4")
        #expect(home.read() == ["# my keys", "ssh-ed25519 AAAA someone", keep, sameKeyElsewhere, "no newline at end"].joined(separator: "\n"))
        let after = try #require(Posix.lstat(home.authorizedKeys))
        #expect(after.st_ino == before.st_ino)
        #expect(after.st_mode & 0o7777 == 0o600)
        #expect(Posix.lstat(home.paths.lockDir) == nil, "the lock was let go")
        #expect(try String(contentsOfFile: home.paths.backup, encoding: .utf8) == text)
    }

    @Test func aCleanRevokeSucceedsAndOnlyThen() throws {
        let home = try TempHome()
        let drop = Self.phoneLine("kelpie-drop"), keep = Self.phoneLine("kelpie-keep")
        try home.write("ssh-ed25519 AAAA someone\n" + drop + "\n" + keep + "\n")
        let result = Self.run(["revoke", Self.fingerprint(of: drop)], home, answer: true)
        #expect(result.status == 0, "\(result.err)")
        #expect(!result.out.contains("Warning"))
        #expect(result.err.isEmpty)
        #expect(home.read() == "ssh-ed25519 AAAA someone\n" + keep + "\n")
    }

    @Test func listFlagsAPhoneKeyAlsoOnAnUnmanagedLine() throws {
        let home = try TempHome()
        let line = Self.phoneLine("kelpie-a")
        let bare = line.dropFirst(Discovery.forcedCommandPrefix.count)
        try home.write(line + "\n" + bare + "\n")
        let result = Self.run(["list"], home)
        #expect(result.out.contains("also on line 2, not managed by kelpie-pair"))
    }

    @Test func namesAreShownWithFormatCharactersEscaped() throws {
        let line = Self.phoneLine("kelpie-ab\u{202E}cd\u{200B}e\u{2028}f")
        let phone = try #require(KeyList.phone(line), "recognition is unchanged")
        #expect(KeyList.displayable(phone.name) == "kelpie-ab\\u{202E}cd\\u{200B}e\\u{2028}f")
        #expect(KeyList.displayable("kelpie-x\u{2060}y") == "kelpie-x\\u{2060}y", "other format characters too")
        #expect(KeyList.displayable("kelpie-Zoë") == "kelpie-Zoë")

        let home = try TempHome()
        try home.write(line + "\n")
        let listed = Self.run(["list"], home)
        #expect(!listed.out.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x200B || $0.value == 0x2028 })
        let revoke = Self.run(["revoke", phone.fingerprint], home, answer: false)
        #expect(!revoke.out.unicodeScalars.contains { $0.value == 0x202E })
    }

    @Test func anExpiredBootstrapIsNamedAsSuch() throws {
        let home = try TempHome()
        let now = Int(Date().timeIntervalSince1970)
        let line = try Bootstrap.mint(now: now - 500).line(helperPath: "/usr/local/bin/kelpie-pair", from: nil)
        try home.write(line + "\n")
        let key = try #require(AuthorizedKeys.key(of: line))
        let fp = try #require(KeyList.fingerprint(ofKey: key))
        let result = Self.run(["revoke", fp, "--yes"], home, now: now)
        #expect(result.status == 1)
        #expect(result.err.contains("is an expired pairing"))
        #expect(home.read() == line + "\n")
    }

    @Test func declineLeavesTheFileAlone() throws {
        let home = try TempHome()
        let line = Self.phoneLine()
        try home.write(line + "\n")
        let result = Self.run(["revoke", Self.fingerprint(of: line)], home, answer: false)
        #expect(result.asked)
        #expect(result.status == 1)
        #expect(home.read() == line + "\n")
        #expect(Posix.lstat(home.paths.backup) == nil)
    }

    @Test func yesSkipsTheQuestion() throws {
        let home = try TempHome()
        let line = Self.phoneLine()
        try home.write(line + "\n")
        let result = Self.run(["revoke", Self.fingerprint(of: line), "--yes"], home)
        #expect(!result.asked)
        #expect(result.status == 0)
        #expect(home.read().isEmpty)
    }

    @Test func revokeRefusesANonKelpieLineAndChangesNothing() throws {
        let home = try TempHome()
        let bare = TestKeys.p384Line(comment: "someone@laptop")
        let parts = bare.split(separator: " ")
        try home.write(bare + "\n")
        let fp = try #require(KeyList.fingerprint(ofKey: String(parts[0] + " " + parts[1])))
        let result = Self.run(["revoke", fp, "--yes"], home)
        #expect(result.status == 1)
        #expect(result.err.contains("isn't on a Kelpie phone line"))
        #expect(home.read() == bare + "\n")
    }

    @Test func revokeRefusesALiveBootstrap() throws {
        let home = try TempHome()
        let now = Int(Date().timeIntervalSince1970)
        let line = try Bootstrap.mint(now: now).line(helperPath: "/usr/local/bin/kelpie-pair", from: nil)
        try home.write(line + "\n")
        let fp = try #require(KeyList.parse(Data(line.utf8), now: now).bootstraps.first?.fingerprint)
        let result = Self.run(["revoke", fp, "--yes"], home, now: now)
        #expect(result.status == 1)
        #expect(result.err.contains("pairing in progress"))
        #expect(home.read() == line + "\n")
    }

    @Test func revokeWaitsForTheLock() throws {
        let home = try TempHome()
        let line = Self.phoneLine()
        try home.write("ssh-ed25519 AAAA someone\n" + line + "\n")
        let fp = Self.fingerprint(of: line)
        // Another live holder (this process) has the lock.
        mkdir(home.paths.lockDir, 0o700)
        try "\(getpid())\n".write(toFile: home.paths.lockDir + "/pid", atomically: false, encoding: .utf8)

        let done = DispatchSemaphore(value: 0)
        let env = home.environment
        Thread {
            _ = KeyCommands.run(["revoke", fp, "--yes"], environment: env, output: { _ in }, errors: { _ in })
            done.signal()
        }.start()
        #expect(done.wait(timeout: .now() + 0.4) == .timedOut, "it waits while the lock is held")
        #expect(home.read().contains(line))
        unlink(home.paths.lockDir + "/pid")
        rmdir(home.paths.lockDir)
        #expect(done.wait(timeout: .now() + 5) == .success)
        #expect(home.read() == "ssh-ed25519 AAAA someone\n")
    }

    @Test func aLineChangedAfterTheListingIsNotRemoved() throws {
        let home = try TempHome()
        let line = Self.phoneLine()
        try home.write(line + "\n")
        let chosen = try KeyList.select(Self.fingerprint(of: line), in: KeyList.read(AuthorizedKeys(paths: home.paths)))
        // Someone edits the line (renames the phone) between the listing and the confirmation.
        let edited = line.replacingOccurrences(of: "kelpie-test-phone", with: "kelpie-other")
        try home.write(edited + "\n")
        let removal = try KeyList.revoke(chosen, from: AuthorizedKeys(paths: home.paths))
        #expect(removal.removed.isEmpty)
        #expect(home.read() == edited + "\n")
        #expect(KeyCommands.summary(removal, wanted: 1).contains("Nothing removed"))
    }

    @Test func badArgumentsAreRefused() throws {
        let home = try TempHome()
        #expect(Self.run(["revoke"], home).status == 1)
        #expect(Self.run(["revoke", "a", "b"], home).status == 1)
        #expect(Self.run(["list", "extra"], home).status == 1)
        #expect(Self.run(["revoke", "--yes"], home).status == 1)
    }
}
