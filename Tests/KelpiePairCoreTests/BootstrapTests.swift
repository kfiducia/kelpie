import CryptoKit
import Darwin
import Foundation
import HerdrKit
import NIOSSH
import Testing
@testable import KelpiePairCore

@Suite struct BootstrapTests {
    let id = "Qk3xAAAAAAAAAAAAAAAAAA"

    @Test func mintMakesAFreshIDSeedAndExpiry() throws {
        let a = try Bootstrap.mint(now: 1_000)
        let b = try Bootstrap.mint(now: 1_000)
        #expect(PairingCode.isID(a.id))
        #expect(a.id != b.id)
        #expect(a.seed.count == 32)
        #expect(a.expires == 1_120)
        #expect(try a.publicKey() != b.publicKey())
        #expect(PairingCode.isPinnableHostKey(try a.publicKey()), "a real ssh-ed25519 key")
    }

    @Test func theLineIsExactlyTheDesignsShape() throws {
        let line = BootstrapLine.make(id: id, publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA", expires: 1_797_604_320,
                                      helperPath: "/opt/homebrew/bin/kelpie-pair",
                                      from: ["100.64.0.0/10", "fd7a:115c:a1e0::/48", "192.0.2.0/24", "2001:db8:1::/64", "127.0.0.1", "::1"])
        #expect(line == #"restrict,from="100.64.0.0/10,fd7a:115c:a1e0::/48,192.0.2.0/24,2001:db8:1::/64,127.0.0.1,::1",expiry-time="20261218143200Z",command="/opt/homebrew/bin/kelpie-pair accept --id Qk3xAAAAAAAAAAAAAAAAAA" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA kelpie-pair:Qk3xAAAAAAAAAAAAAAAAAA:exp:1797604320"#)
        let noFrom = BootstrapLine.make(id: id, publicKey: "ssh-ed25519 AAAA", expires: 1_797_604_320, helperPath: "/k", from: nil)
        #expect(noFrom.hasPrefix(#"restrict,expiry-time="20261218143200Z",command="/k accept --id "#))
    }

    @Test func expiryTimeIsUTC() {
        #expect(BootstrapLine.expiryTime(0) == "19700101000000")
        #expect(BootstrapLine.expiryTime(1_797_604_320) == "20261218143200")
    }

    @Test func helperPathsThatTheOptionOrShellWouldMisreadAreRefused() throws {
        try BootstrapLine.checkHelperPath("/opt/homebrew/bin/kelpie-pair")
        try BootstrapLine.checkHelperPath("/Users/a.person/src/kelpie/.build/release/kelpie-pair")
        for bad in ["relative/kelpie-pair", "/Users/A Person/kelpie-pair", "/tmp/a\"b", "/tmp/a\\b", "/tmp/a\tb",
                    "/tmp/a\nb", "/tmp/a\u{1B}b", "/tmp/a\u{85}b", "/tmp/a\u{A0}b"]
                    + "$`';&|()<>*?[]{}~!#".map({ "/tmp/a\($0)b" }) {
            #expect(throws: PairRefusal.self, "\(bad.debugDescription)") { try BootstrapLine.checkHelperPath(bad) }
        }
    }

    // MARK: The start-up sweep

    func bootstrapLine(id: String? = nil, expires: Int, from: [String]? = ["192.0.2.0/24", "127.0.0.1", "::1"],
                       path: String = "/usr/local/bin/kelpie-pair") throws -> String {
        let b = try Bootstrap.mint(now: expires - 120)
        return BootstrapLine.make(id: id ?? b.id, publicKey: try b.publicKey(), expires: expires, helperPath: path, from: from)
    }

    @Test func theSweepTakesOnlyExpiredLinesOfTheFullStructure() throws {
        let now = 1_800_000_000
        let expired = try bootstrapLine(expires: now - 10)
        #expect(BootstrapLine.isExpiredBootstrap(expired, now: now))
        #expect(BootstrapLine.isExpiredBootstrap(try bootstrapLine(expires: now - 10, from: nil), now: now), "--no-from lines too")
        #expect(!BootstrapLine.isExpiredBootstrap(try bootstrapLine(expires: now + 10), now: now), "not yet expired")
        #expect(!BootstrapLine.isExpiredBootstrap(try bootstrapLine(expires: now), now: now), "expires this second")
    }

    @Test func theSweepLeavesNearMissesAlone() throws {
        let now = 1_800_000_000
        let good = try bootstrapLine(expires: now - 10)
        let id = String(good.components(separatedBy: "--id ")[1].prefix(22))
        let blob = String(good.components(separatedBy: "ssh-ed25519 ")[1].split(separator: " ")[0])
        let other = String(id.reversed())
        var misses = [
            good + " ",                                              // something after the comment
            " " + good,                                              // leading space
            good + "\r",
            "# " + good,
            good.replacingOccurrences(of: "restrict,", with: "restrict,no-pty,"),  // an extra option
            good.replacingOccurrences(of: "restrict,", with: ""),    // no restrict
            good.replacingOccurrences(of: "Z\",command", with: "\",command"),  // expiry-time without Z
            good.replacingOccurrences(of: ":exp:\(now - 10)", with: ":exp:\(now - 11)"),  // exp and expiry-time disagree
            good.replacingOccurrences(of: "kelpie-pair:\(id)", with: "kelpie-pair:\(other)"),  // ids differ
            good.replacingOccurrences(of: "accept --id", with: "accept --verbose --id"),
            good.replacingOccurrences(of: "\"/usr/local/bin/kelpie-pair", with: "\"kelpie-pair"),  // relative path
            good.replacingOccurrences(of: "ssh-ed25519 ", with: "ecdsa-sha2-nistp384 "),
            good.replacingOccurrences(of: "kelpie-pair:\(id)", with: "kelpie-pairx:\(id)"),
            good.replacingOccurrences(of: "from=\"192.0.2.0/24,", with: "from=\"192.0.2.0/24 ,"),
        ]
        // A key blob that isn't an Ed25519 key.
        misses.append(good.replacingOccurrences(of: blob, with: "AAAAC3NzaC1lZDI1NTE5AAAAIA=="))
        // The id 21 characters.
        misses.append(good.replacingOccurrences(of: id, with: String(id.dropLast())))
        // A person's own line that happens to mention kelpie-pair.
        misses.append("ssh-ed25519 \(blob) kelpie-pair:\(id):exp:\(now - 10)")
        for miss in misses {
            #expect(miss != good)
            #expect(!BootstrapLine.isExpiredBootstrap(miss, now: now), "\(miss.debugDescription)")
        }
    }

    /// A self-test throwaway line, as `SelfTest.login` writes it: the pairing's options and
    /// comment, with a key of one of the phone's types.
    func throwawayLine(_ type: String, expires: Int, from: [String]? = ["192.0.2.0/24", "127.0.0.1", "::1"]) throws -> String {
        let b = try Bootstrap.mint(now: expires - 120)
        let key = String(openSSHPublicKey: try KeyProbe.throwawayKey(type).publicKey)
        return BootstrapLine.make(id: b.id, publicKey: key, expires: expires, helperPath: "/usr/local/bin/kelpie-pair", from: from)
    }

    @Test func theSweepTakesTheSelfTestsExpiredThrowawayLines() throws {
        let now = 1_800_000_000
        for type in KeyProbe.loginCandidates + KeyProbe.bootstrapCandidates {
            #expect(BootstrapLine.isExpiredBootstrap(try throwawayLine(type, expires: now - 10), now: now), "\(type)")
            #expect(BootstrapLine.isExpiredBootstrap(try throwawayLine(type, expires: now - 10, from: nil), now: now), "\(type), --no-from")
            #expect(!BootstrapLine.isExpiredBootstrap(try throwawayLine(type, expires: now + 10), now: now), "\(type) not yet expired")
            #expect(!BootstrapLine.isExpiredBootstrap(try throwawayLine(type, expires: now), now: now), "\(type) expires this second")
        }
    }

    @Test func theSweepLeavesThrowawayNearMissesAlone() throws {
        let now = 1_800_000_000
        let p384 = try throwawayLine("ecdsa-sha2-nistp384", expires: now - 10)
        let hybrid = try throwawayLine(MLDSA44Ed25519Key.algorithm, expires: now - 10)
        func blob(_ line: String, _ type: String) -> String {
            String(line.components(separatedBy: type + " ")[1].split(separator: " ")[0])
        }
        let p384Blob = blob(p384, "ecdsa-sha2-nistp384")
        let hybridBlob = blob(hybrid, MLDSA44Ed25519Key.algorithm)
        // A P-256 key: never a type the probe writes.
        let p256 = String(openSSHPublicKey: NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey()).publicKey)
        // The hybrid blob cut short by one 3-byte group: still base64, no longer 1344 bytes of key.
        var shortHybrid = Data(base64Encoded: hybridBlob)!
        shortHybrid.removeLast(3)
        let misses = [
            p384.replacingOccurrences(of: "ecdsa-sha2-nistp384 \(p384Blob)", with: p256),
            p384.replacingOccurrences(of: "ecdsa-sha2-nistp384 ", with: MLDSA44Ed25519Key.algorithm + " "),  // type and blob disagree
            hybrid.replacingOccurrences(of: MLDSA44Ed25519Key.algorithm + " ", with: "ecdsa-sha2-nistp384 "),
            hybrid.replacingOccurrences(of: hybridBlob, with: shortHybrid.base64EncodedString()),
            p384.replacingOccurrences(of: "ecdsa-sha2-nistp384 ", with: "ecdsa-sha2-nistp521 "),
            p384.replacingOccurrences(of: "ecdsa-sha2-nistp384 ", with: "sk-ecdsa-sha2-nistp256@openssh.com "),
            p384 + " ",
            p384.replacingOccurrences(of: "restrict,", with: ""),
            hybrid.replacingOccurrences(of: "restrict,", with: "restrict,no-pty,"),
            // The phone's own enrolled line is never swept.
            Discovery.restrictedLine("ecdsa-sha2-nistp384 \(p384Blob) kelpie-phone"),
            "ecdsa-sha2-nistp384 \(p384Blob) " + String(p384.split(separator: " ").last!),
        ]
        for miss in misses {
            #expect(!BootstrapLine.isExpiredBootstrap(miss, now: now), "\(miss.debugDescription)")
        }
    }

    @Test func theSweepRemovesOnlyExpiredBootstrapLinesFromTheFile() throws {
        let home = try TempHome()
        let now = Int(Date().timeIntervalSince1970)
        let expired = try bootstrapLine(expires: now - 60)
        let live = try bootstrapLine(expires: now + 60)
        let nearMiss = expired + " "
        let mine = "ssh-ed25519 KEEP someone@else"
        try home.write([mine, expired, live, nearMiss].joined(separator: "\n") + "\n")
        let removal = try AuthorizedKeys(paths: home.paths).remove(where: { BootstrapLine.isExpiredBootstrap($0, now: now) })
        #expect(removal.removed == [expired])
        #expect(home.lines() == [mine, live, nearMiss])
    }

    // MARK: from=

    let lan = [
        NetInterface(name: "lo0", address: IPAddress("127.0.0.1")!, prefixLength: 8, isLoopback: true),
        NetInterface(name: "lo0", address: IPAddress("::1")!, prefixLength: 128, isLoopback: true),
        NetInterface(name: "en0", address: IPAddress("192.0.2.17")!, prefixLength: 24),
        NetInterface(name: "en0", address: IPAddress("fe80::1")!, prefixLength: 64),
        NetInterface(name: "en0", address: IPAddress("2001:db8:1::17")!, prefixLength: 64),
        NetInterface(name: "en1", address: IPAddress("198.51.100.200")!, prefixLength: 22),
        NetInterface(name: "utun4", address: IPAddress("100.101.102.103")!, prefixLength: 32, isPointToPoint: true),
        NetInterface(name: "utun4", address: IPAddress("fd7a:115c:a1e0::1234")!, prefixLength: 128, isPointToPoint: true),
        NetInterface(name: "utun5", address: IPAddress("203.0.113.9")!, prefixLength: 32, isPointToPoint: true),
        NetInterface(name: "en2", address: IPAddress("192.0.2.200")!, prefixLength: 24, isUp: false),
    ]

    @Test func fromCoversTheAdvertisedSubnetsInBothFamilies() {
        #expect(FromList.build(advertised: ["studio.example.ts.net", "100.101.102.103", "192.0.2.17"], interfaces: lan)
            == ["100.64.0.0/10", "fd7a:115c:a1e0::/48", "192.0.2.0/24", "2001:db8:1::/64", "127.0.0.1", "::1"])
    }

    @Test func fromUsesRealPrefixLengths() {
        #expect(FromList.build(advertised: ["198.51.100.200"], interfaces: lan) == ["198.51.100.0/22", "127.0.0.1", "::1"])
    }

    @Test func aTailnetAddressAloneBringsBothTailnetRanges() {
        #expect(FromList.build(advertised: ["100.101.102.103"], interfaces: lan)
            == ["100.64.0.0/10", "fd7a:115c:a1e0::/48", "127.0.0.1", "::1"])
        #expect(FromList.build(advertised: ["studio.example.ts.net"], interfaces: lan)
            == ["100.64.0.0/10", "fd7a:115c:a1e0::/48", "127.0.0.1", "::1"])
    }

    @Test func anOverrideNameCoversEveryLAN() {
        #expect(FromList.build(advertised: ["studio.local"], interfaces: lan)
            == ["192.0.2.0/24", "2001:db8:1::/64", "198.51.100.0/22", "127.0.0.1", "::1"])
        #expect(FromList.build(advertised: ["203.0.113.50"], interfaces: lan) == ["127.0.0.1", "::1"],
                "an address on no interface (NAT) adds nothing: --no-from is the way out")
    }

    @Test func ipMasking() {
        #expect(IPAddress("192.0.2.17")!.masked(24).description == "192.0.2.0")
        #expect(IPAddress("198.51.103.255")!.masked(22).description == "198.51.100.0")
        #expect(IPAddress("2001:db8:1:2:3::17")!.masked(48).description == "2001:db8:1::")
        #expect(IPAddress("100.127.0.1")!.isTailnet && !IPAddress("100.128.0.1")!.isTailnet)
        #expect(IPAddress("fd7a:115c:a1e0:ab::1")!.isTailnet && !IPAddress("fd7a:115c:a1e1::1")!.isTailnet)
    }

    @Test func theRealInterfacesHaveLoopback() {
        #expect(NetInterface.current().contains { $0.address == IPAddress("127.0.0.1")! && $0.prefixLength == 8 })
    }

    // MARK: Addresses

    @Test func addressesComeNameThenTailnetThenLAN() {
        #expect(AddressList.collect(magicDNSName: "studio.example.ts.net.", interfaces: lan)
            == ["studio.example.ts.net", "100.101.102.103", "192.0.2.17", "198.51.100.200"])
        #expect(AddressList.collect(magicDNSName: nil, interfaces: lan) == ["100.101.102.103", "192.0.2.17", "198.51.100.200"])
        let many = (1...6).map { NetInterface(name: "en\($0)", address: IPAddress("192.0.2.\($0)")!, prefixLength: 24) }
        #expect(AddressList.collect(magicDNSName: nil, interfaces: many).count == 4, "a code holds at most four")
    }

    @Test func overrideAddressesGoThroughTheKeyscanAllowlist() throws {
        #expect(try AddressList.override(["studio.local", "192.0.2.1", "[2001:db8::1]"]) == ["studio.local", "192.0.2.1", "[2001:db8::1]"])
        for bad in ["-oProxyCommand=x", "a b", "host;rm", "", " host"] {
            #expect(throws: PairRefusal.self) { try AddressList.override([bad]) }
        }
        #expect(throws: PairRefusal.self) { try AddressList.override(["a", "b", "c", "d", "e"]) }
    }

    @Test func magicDNSNameComesFromTailscaleStatus() {
        let json = #"{"Self": {"DNSName": "studio.example.ts.net.", "TailscaleIPs": ["100.101.102.103"]}}"#
        let name = AddressList.magicDNSName(runner: { _, args in args == ["status", "--json"] ? json : nil })
        // Only when a Tailscale binary is installed; otherwise nil.
        if name != nil { #expect(name == "studio.example.ts.net") }
    }

    // MARK: Tailscale SSH

    @Test func tailnetAddressesWhereTailscaleSSHAnswersAreDropped() {
        let banners = ["100.101.102.103": "SSH-2.0-Tailscale", "studio.example.ts.net": "SSH-2.0-Tailscale",
                       "192.0.2.17": "SSH-2.0-Tailscale", "fd7a:115c:a1e0::1": "SSH-2.0-OpenSSH_10.5"]
        var asked: [String] = []
        let (kept, dropped) = TailscaleSSHCheck.filter(
            ["studio.example.ts.net", "100.101.102.103", "fd7a:115c:a1e0::1", "192.0.2.17"], port: 22,
            banner: { host, _ in asked.append(host); return banners[host] })
        #expect(kept == ["fd7a:115c:a1e0::1", "192.0.2.17"])
        #expect(dropped == ["studio.example.ts.net", "100.101.102.103"])
        #expect(!asked.contains("192.0.2.17"), "only tailnet addresses are asked")
    }

    @Test func theBannerReaderReadsOnlyTheFirstLine() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(fd, 1)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        let received = Flag()
        Thread {
            let c = accept(fd, nil, nil)
            _ = "SSH-2.0-Tailscale\r\nmore".withCString { write(c, $0, strlen($0)) }
            // The reader sends nothing.
            if Posix.waitReadable(c, milliseconds: 500), let data = Posix.read(c), !data.isEmpty { received.set() }
            close(c)
        }.start()
        #expect(TailscaleSSHCheck.readBanner(host: "127.0.0.1", port: port) == "SSH-2.0-Tailscale")
        #expect(!received.isSet)
        #expect(TailscaleSSHCheck.readBanner(host: "127.0.0.1", port: 1, timeout: 1) == nil)
    }

    // MARK: Pre-flight

    @Test func theHostKeyIsTheFirstTypeThePhonePins() throws {
        let home = try TempHome()
        let etc = home.path + "/etc"
        try FileManager.default.createDirectory(atPath: etc, withIntermediateDirectories: false)
        let ed = TestKeys.hostKey()
        let p384 = String(TestKeys.p384Line().split(separator: " ").prefix(2).joined(separator: " "))
        try "\(p384) root@host\n".write(toFile: etc + "/ssh_host_ecdsa_key.pub", atomically: false, encoding: .utf8)
        #expect(try Preflight.hostKey(environment: [:], etcSSH: etc) == p384)
        try "\(ed) root@host\n".write(toFile: etc + "/ssh_host_ed25519_key.pub", atomically: false, encoding: .utf8)
        #expect(try Preflight.hostKey(environment: [:], etcSSH: etc) == ed)
        #expect(try Preflight.hostKey(environment: ["HERDR_HOST_KEY_FILE": etc + "/ssh_host_ecdsa_key.pub"], etcSSH: etc) == p384)
        try "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ root@host\n".write(toFile: etc + "/rsa.pub", atomically: false, encoding: .utf8)
        #expect(throws: PairRefusal.self) { try Preflight.hostKey(environment: ["HERDR_HOST_KEY_FILE": etc + "/rsa.pub"]) }
    }

    /// A stand-in login shell: the system profile would set its own PATH, so the test's shell
    /// sets one, and insists on being run as `<shell> -lc '<command>'`.
    func fakeLoginShell(_ home: TempHome, withHC: Bool) throws -> String {
        let bin = home.path + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        if withHC {
            try "#!/bin/sh\n".write(toFile: bin + "/hc", atomically: false, encoding: .utf8)
            chmod(bin + "/hc", 0o755)
        }
        let shell = home.path + "/login-shell"
        try "#!/bin/sh\nPATH=\(bin):/usr/bin:/bin\n[ \"$1\" = -lc ] || exit 9\neval \"$2\"\n"
            .write(toFile: shell, atomically: false, encoding: .utf8)
        chmod(shell, 0o755)
        return shell
    }

    @Test func hcIsLookedUpThroughTheLoginShell() throws {
        let without = try TempHome()
        #expect(throws: PairRefusal.self) { try Preflight.findHC(shell: try fakeLoginShell(without, withHC: false)) }
        let with = try TempHome()
        #expect(try Preflight.findHC(shell: try fakeLoginShell(with, withHC: true)) == with.path + "/bin/hc")
    }

    @Test func theLoginShellComesFromThePasswordDatabase() {
        #expect(Preflight.loginShell().hasPrefix("/"))
    }

    @Test func preflightReportsWhatACodeWouldCarry() throws {
        let home = try TempHome()
        let shell = try fakeLoginShell(home, withHC: true)
        let hostKeyFile = home.path + "/host.pub"
        let hostKey = TestKeys.hostKey()
        try (hostKey + "\n").write(toFile: hostKeyFile, atomically: false, encoding: .utf8)

        var preflight = Preflight(paths: home.paths)
        preflight.shell = shell
        preflight.environment = ["HERDR_HOST_KEY_FILE": hostKeyFile]
        preflight.interfaces = { [NetInterface(name: "en0", address: IPAddress("192.0.2.17")!, prefixLength: 24),
                                  NetInterface(name: "utun4", address: IPAddress("100.101.102.103")!, prefixLength: 32, isPointToPoint: true)] }
        preflight.magicDNSName = { "studio.example.ts.net" }
        preflight.banner = { host, _ in host == "100.101.102.103" ? "SSH-2.0-Tailscale" : "SSH-2.0-OpenSSH_10.5" }
        let report = try preflight.run()
        #expect(report.hcPath == home.path + "/bin/hc")
        #expect(report.hostKey == hostKey)
        #expect(report.addresses == ["studio.example.ts.net", "192.0.2.17"])
        #expect(report.droppedForTailscaleSSH == ["100.101.102.103"])

        preflight.addressOverride = ["-bad"]
        #expect(throws: PairRefusal.self) { try preflight.run() }
        preflight.addressOverride = nil
        preflight.banner = { _, _ in "SSH-2.0-Tailscale" }
        preflight.interfaces = { [] }
        #expect(throws: PairRefusal.self, "every address is Tailscale SSH") { try preflight.run() }
    }

    // MARK: The command line

    @Test func commandLine() throws {
        #expect(try PairCommand.parse(["--check", "--port", "2222", "--address", "a", "--address", "b", "--no-from"])
            == PairCommand.Options(port: 2222, addresses: ["a", "b"], noFrom: true, check: true))
        #expect(throws: PairRefusal.self) { try PairCommand.parse(["--port", "0"]) }
        #expect(throws: PairRefusal.self) { try PairCommand.parse(["--address"]) }
        #expect(throws: PairRefusal.self) { try PairCommand.parse(["--bogus"]) }
    }

    // MARK: Framing

    @Test func framingStopsAtEndOrAFirstProbe() {
        #expect(OfferFraming.scan(Data("PROBE\n".utf8)) == .probe)
        #expect(OfferFraming.scan(Data("PROBE\r\nmore".utf8)) == .probe)
        #expect(OfferFraming.scan(Data("PROBE".utf8)) == .incomplete)
        #expect(OfferFraming.scan(Data("KELPIE-PAIR-OFFER 1\nPROBE\n".utf8)) == .incomplete, "PROBE only as the first line")
        let offer = "KELPIE-PAIR-OFFER 1\nkey x\nend\n"
        #expect(OfferFraming.scan(Data((offer + "trailing").utf8)) == .offer(Data(offer.utf8)))
        #expect(OfferFraming.scan(Data("KELPIE-PAIR-OFFER 1\nkey x\nend".utf8)) == .incomplete, "end needs its newline")
        #expect(OfferFraming.scan(Data(repeating: 0x41, count: 8192)) == .tooLarge)
        let big = "KELPIE-PAIR-OFFER 1\n" + String(repeating: "a", count: 8200) + "\nend\n"
        #expect(OfferFraming.scan(Data(big.utf8)) == .tooLarge)
    }
}
