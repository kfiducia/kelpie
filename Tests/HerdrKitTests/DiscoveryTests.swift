#if os(macOS)
import Foundation
import Testing
@testable import HerdrKit

@Suite struct DiscoveryTests {
    @Test func offersOnlyMachinesNotOnThePhoneYet() {
        let added = ["studio.example.ts.net", "100.64.0.7"]
        #expect(Discovery.unadded(known: ["sixteen", "studio", "fourteen", "sixteen", ""], addedHosts: added,
                                  via: "studio.example.ts.net") == ["fourteen", "sixteen"])
        // The core it was asked through never offers itself.
        #expect(Discovery.unadded(known: ["m2air"], addedHosts: [], via: "m2air.example.ts.net").isEmpty)
        #expect(Discovery.shortName("100.64.0.7") == "100.64.0.7")
        // Added by IP: its core's own name says it's already here. Case doesn't matter.
        #expect(Discovery.unadded(known: ["sixteen", "MacBook"], addedHosts: ["100.64.0.9", "macbook.example.ts.net"],
                                  addedCores: ["sixteen"], via: "100.64.0.1", viaCore: "studio").isEmpty)
        #expect(Discovery.unadded(known: ["studio"], addedHosts: [], via: "100.64.0.1", viaCore: "studio").isEmpty)
        #expect(Discovery.shortName("twenty7") == "twenty7")
    }

    @Test func suggestsAddressesTheWayTheFirstMachineIsReached() {
        #expect(Discovery.domainSuffix(of: "studio.example.ts.net") == ".example.ts.net")
        #expect(Discovery.domainSuffix(of: "studio") == "")
        #expect(Discovery.domainSuffix(of: "100.64.1.2") == "")
        #expect(Discovery.domainSuffix(of: "fd7a::1") == "")
    }

    @Test func theKeyscanArgvKeepsTheAddressOutOfOptionsAndShells() {
        #expect(Discovery.keyscanArgv(" sixteen.example.ts.net ") == ["ssh-keyscan", "-T", "5", "-t", "ed25519", "--", "sixteen.example.ts.net"])
        #expect(Discovery.keyscanArgv("[fd7a:115c:a1e0::1%utun4]")?.last == "[fd7a:115c:a1e0::1%utun4]")
        #expect(Discovery.keyscanArgv("-oProxyCommand=x") == nil)
        #expect(Discovery.keyscanArgv("a b") == nil)
        #expect(Discovery.keyscanArgv("a;b") == nil)
        #expect(Discovery.keyscanArgv("a$(x)") == nil)
        #expect(Discovery.keyscanArgv("") == nil)
    }

    @Test func readsTheScannedHostKeyAndTheTailscaleBanner() {
        let out = "sixteen.example.ts.net ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK7x\n"
        let tailscale = Discovery.scan(stdout: out, stderr: "# sixteen.example.ts.net:22 SSH-2.0-Tailscale\n")
        #expect(tailscale == Discovery.Scan(key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK7x", tailscale: true))
        #expect(Discovery.scan(stdout: out, stderr: "# sixteen.example.ts.net:22 SSH-2.0-OpenSSH_10.5\n").tailscale == false)
        #expect(Discovery.scan(stdout: "") == Discovery.Scan(key: nil, tailscale: false))
        #expect(Discovery.scan(stdout: "host ecdsa-sha2-nistp256 AAAAE2VjZHNh\n").key == nil, "P-256 is refused by the phone")
        #expect(Discovery.scan(stdout: "host ssh-ed25519 not*base64\n").key == nil)
        #expect(Discovery.scan(stdout: "x ssh-rsa AAAAB3Nz\r\nx\tssh-ed25519\tAAAAC3Nz\r\n").key == "ssh-ed25519 AAAAC3Nz")
        #expect(Discovery.scan(stdout: "x ssh-ed25519 AAAAC3Nz # SSH-2.0-Tailscale\n").tailscale == false, "only a comment line counts")
    }

    @Test func tailnetAddresses() {
        #expect(Discovery.isTailnet("sixteen.example.ts.net"))
        #expect(Discovery.isTailnet("Sixteen.Example.TS.NET."))
        #expect(Discovery.isTailnet("100.64.0.1"))
        #expect(Discovery.isTailnet("100.127.255.254"))
        #expect(Discovery.isTailnet("[fd7a:115c:a1e0::1]"))
        #expect(!Discovery.isTailnet("100.128.0.1"))
        #expect(!Discovery.isTailnet("192.168.1.5"))
        #expect(!Discovery.isTailnet("sixteen.local"))
        #expect(!Discovery.isTailnet("ts.net.evil.com"))
        #expect(!Discovery.isTailnet("100.64.0"))
    }

    @Test func theScannedKeyIsPinnedOnlyWhenItIsSshdsOrTailscaleOverTheTailnet() {
        let ts = "sixteen.example.ts.net", lan = "sixteen.lan"
        let file = "ssh-ed25519 FILE", tailscaleKey = "ssh-ed25519 TAILSCALE"
        // Equal keys: that key.
        #expect(Discovery.pin(file: file, scan: .init(key: file, tailscale: false), address: lan) == .key(file))
        // Tailscale SSH at a tailnet address answers with its own key: it wins.
        #expect(Discovery.pin(file: file, scan: .init(key: tailscaleKey, tailscale: true), address: ts) == .key(tailscaleKey))
        #expect(Discovery.pin(file: file, scan: .init(key: tailscaleKey, tailscale: true), address: "100.101.1.2") == .key(tailscaleKey))
        // Different and not clearly Tailscale (no banner, or not over the tailnet): refused.
        #expect(Discovery.pin(file: file, scan: .init(key: "ssh-ed25519 OTHER", tailscale: false), address: ts)
            == .differs(file: file, scanned: "ssh-ed25519 OTHER"))
        #expect(Discovery.pin(file: file, scan: .init(key: "ssh-ed25519 OTHER", tailscale: true), address: lan)
            == .differs(file: file, scanned: "ssh-ed25519 OTHER"), "a banner alone can be forged off the tailnet")
        // No file key: Tailscale's over the tailnet, else nothing (the first connection pins).
        #expect(Discovery.pin(file: nil, scan: .init(key: tailscaleKey, tailscale: true), address: ts) == .key(tailscaleKey))
        #expect(Discovery.pin(file: nil, scan: .init(key: "ssh-ed25519 OTHER", tailscale: false), address: lan) == .key(nil))
        // No scan: the file's.
        #expect(Discovery.pin(file: file, scan: .init(key: nil, tailscale: false), address: ts) == .key(file))
        #expect(Discovery.pin(file: nil, scan: .init(key: nil, tailscale: false), address: ts) == .key(nil))
    }

    @Test func linesAreRestrictedToHcConnect() {
        let lines = Discovery.restrictedLines("ssh-ed25519 AAAA phone\necdsa-sha2-nistp384 BBBB phone")
        #expect(lines == [
            "restrict,command=\"exec $SHELL -lc 'exec hc connect'\" ssh-ed25519 AAAA phone",
            "restrict,command=\"exec $SHELL -lc 'exec hc connect'\" ecdsa-sha2-nistp384 BBBB phone",
        ])
    }

    /// Runs the real script in a throwaway home: adds only what's missing, keeps what's there,
    /// and reports the user and host key.
    @Test func theScriptAddsOnlyMissingLinesAndKeepsTheRest() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("herdr-discovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let ak = home.appendingPathComponent(".ssh/authorized_keys")
        let existing = "ssh-ed25519 KEEP someone@else\n" + Discovery.restrictedLines("ssh-ed25519 AAAA phone")[0] + "\n"
        try existing.write(to: ak, atomically: true, encoding: .utf8)
        let hostKey = home.appendingPathComponent("host.pub")
        try "ssh-ed25519 HOSTKEY root@machine\n".write(to: hostKey, atomically: true, encoding: .utf8)

        let input = Discovery.restrictedLines("ssh-ed25519 AAAA phone\necdsa-sha2-nistp384 BBBB phone").joined(separator: "\n") + "\n"
        func run() throws -> (String, Int32) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", Discovery.authorizeScript]
            p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "HERDR_HOST_KEY_FILE": hostKey.path]
            let stdin = Pipe(), stdout = Pipe()
            p.standardInput = stdin
            p.standardOutput = stdout
            try p.run()
            stdin.fileHandleForWriting.write(Data(input.utf8))
            try stdin.fileHandleForWriting.close()
            p.waitUntilExit()
            return (String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), p.terminationStatus)
        }

        let (out, code) = try run()
        #expect(code == 0)
        let facts = Discovery.facts(out)
        #expect(facts["added"] == "1")
        #expect(facts["user"] == NSUserName())
        #expect(facts["hostkey"] == "ssh-ed25519 HOSTKEY")
        let after = try String(contentsOf: ak, encoding: .utf8)
        #expect(after.hasPrefix(existing), "nothing already there is touched")
        #expect(after.split(separator: "\n").count == 3)

        let (again, _) = try run()
        #expect(Discovery.facts(again)["added"] == "0", "running twice adds nothing")
        let mode = try FileManager.default.attributesOfItem(atPath: ak.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func aLastLineWithoutANewlineIsLeftWhole() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("herdr-discovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let ak = home.appendingPathComponent(".ssh/authorized_keys")
        try "ssh-ed25519 KEEP someone@else".write(to: ak, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", Discovery.authorizeScript]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "HERDR_HOST_KEY_FILE": "/nonexistent"]
        let stdin = Pipe()
        p.standardInput = stdin
        p.standardOutput = Pipe()
        try p.run()
        stdin.fileHandleForWriting.write(Data("restrict ssh-ed25519 AAAA phone\n".utf8))
        try stdin.fileHandleForWriting.close()
        p.waitUntilExit()
        let lines = try String(contentsOf: ak, encoding: .utf8).split(separator: "\n")
        #expect(lines == ["ssh-ed25519 KEEP someone@else", "restrict ssh-ed25519 AAAA phone"])
    }

    @Test func aKeyAlreadyThereUnderAnotherCommentIsNotAddedAgain() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("herdr-discovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let ak = home.appendingPathComponent(".ssh/authorized_keys")
        let old = Discovery.restrictedLines("ssh-mldsa44-ed25519@openssh.com AA+/= herdr-phone-example\necdsa-sha2-nistp384 BB+/= herdr-phone-example")
        try (old.joined(separator: "\n") + "\n").write(to: ak, atomically: true, encoding: .utf8)
        let input = Discovery.restrictedLines("ssh-mldsa44-ed25519@openssh.com AA+/= kelpie-Kyle's iPhone\necdsa-sha2-nistp384 BB+/= kelpie-Kyle's iPhone\nssh-ed25519 CC kelpie-Kyle's iPhone").joined(separator: "\n") + "\n"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", Discovery.authorizeScript]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "HERDR_HOST_KEY_FILE": "/nonexistent"]
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        try p.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        p.waitUntilExit()
        let out = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(Discovery.facts(out)["added"] == "1", "only the key that wasn't there yet")
        let lines = try String(contentsOf: ak, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(Array(lines.prefix(2)) == old, "the old lines are untouched")
        #expect(lines[2].hasSuffix("ssh-ed25519 CC kelpie-Kyle's iPhone"))
    }
}
#endif

@Suite struct StartTargetTests {
    @Test func aMachineReachedThroughAnotherSaysSo() {
        let direct = StartTarget(host: "studio.example.ts.net", machine: nil)
        #expect(direct.title == "studio" && direct.name == "studio" && direct.id == "studio.example.ts.net")
        let through = StartTarget(host: "studio.example.ts.net", machine: "sixteen")
        #expect(through.title == "sixteen (via studio)")
        #expect(through.name == "sixteen")
        #expect(through.id == "studio.example.ts.net|sixteen")
    }
}
