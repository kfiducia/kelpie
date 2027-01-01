import Darwin
import Foundation
import HerdrKit

/// An IPv4 or IPv6 address as bytes.
public struct IPAddress: Hashable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]
    public var isV4: Bool { bytes.count == 4 }

    public init?(_ text: String) {
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }
    }

    public init(bytes: [UInt8]) { self.bytes = bytes }

    public var description: String {
        var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        bytes.withUnsafeBytes { raw in
            _ = inet_ntop(isV4 ? AF_INET : AF_INET6, raw.baseAddress, &out, socklen_t(out.count))
        }
        return String(decoding: out.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The first `prefix` bits kept, the rest zero.
    public func masked(_ prefix: Int) -> IPAddress {
        IPAddress(bytes: bytes.enumerated().map { index, byte in
            let bits = max(0, min(8, prefix - index * 8))
            return bits == 8 ? byte : byte & ~(0xFF >> bits)
        })
    }

    func within(_ network: IPAddress, _ prefix: Int) -> Bool {
        bytes.count == network.bytes.count && masked(prefix) == network.masked(prefix)
    }

    public var isLoopback: Bool { isV4 ? bytes[0] == 127 : self == IPAddress("::1")! }
    public var isLinkLocal: Bool {
        isV4 ? bytes[0] == 169 && bytes[1] == 254 : bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80
    }
    /// 100.64.0.0/10 or fd7a:115c:a1e0::/48.
    public var isTailnet: Bool {
        isV4 ? within(IPAddress("100.64.0.0")!, 10) : within(IPAddress("fd7a:115c:a1e0::")!, 48)
    }
}

/// One address on one of the machine's interfaces, from `getifaddrs`.
public struct NetInterface: Equatable, Sendable {
    public var name: String
    public var address: IPAddress
    public var prefixLength: Int
    public var isUp: Bool
    public var isLoopback: Bool
    /// A point-to-point link (a VPN's `utun`): not a LAN.
    public var isPointToPoint: Bool

    public init(name: String, address: IPAddress, prefixLength: Int, isUp: Bool = true, isLoopback: Bool = false,
                isPointToPoint: Bool = false) {
        self.name = name
        self.address = address
        self.prefixLength = prefixLength
        self.isUp = isUp
        self.isLoopback = isLoopback || address.isLoopback
        self.isPointToPoint = isPointToPoint
    }

    /// `192.0.2.0/24`.
    public var network: String { "\(address.masked(prefixLength))/\(prefixLength)" }

    /// A LAN address worth listing: up, not loopback, a VPN or the tailnet, not link-local.
    var isLAN: Bool { isUp && !isLoopback && !isPointToPoint && !address.isLinkLocal && !address.isTailnet }

    /// The machine's interface addresses (IPv4 and IPv6) with their real prefix lengths.
    public static func current() -> [NetInterface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var out: [NetInterface] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = entry.pointee
            guard let addr = ifa.ifa_addr, let mask = ifa.ifa_netmask else { continue }
            let family = Int32(addr.pointee.sa_family)
            let address: IPAddress, maskBytes: [UInt8]
            if family == AF_INET {
                address = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                    var a = p.pointee.sin_addr
                    return IPAddress(bytes: withUnsafeBytes(of: &a) { Array($0) })
                }
                maskBytes = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                    var a = p.pointee.sin_addr
                    return withUnsafeBytes(of: &a) { Array($0) }
                }
            } else if family == AF_INET6 {
                address = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                    var a = p.pointee.sin6_addr
                    return IPAddress(bytes: withUnsafeBytes(of: &a) { Array($0) })
                }
                maskBytes = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                    var a = p.pointee.sin6_addr
                    return withUnsafeBytes(of: &a) { Array($0) }
                }
            } else {
                continue
            }
            let flags = Int32(ifa.ifa_flags)
            out.append(NetInterface(
                name: String(cString: ifa.ifa_name), address: address,
                prefixLength: maskBytes.reduce(0) { $0 + $1.nonzeroBitCount },
                isUp: flags & IFF_UP != 0 && flags & IFF_RUNNING != 0,
                isLoopback: flags & IFF_LOOPBACK != 0,
                isPointToPoint: flags & IFF_POINTOPOINT != 0))
        }
        return out
    }
}

/// The `from=` list on the bootstrap line: the subnets the advertised addresses are on, so a
/// login from anywhere else (an internet-exposed sshd, another VLAN) is refused by sshd.
///
/// - Whenever a tailnet address or name is advertised, both tailnet ranges, `100.64.0.0/10` and
///   `fd7a:115c:a1e0::/48` (a MagicDNS name resolves to IPv6 too, and iOS prefers it).
/// - For each advertised LAN address, every prefix on its interface, IPv4 and IPv6 (real prefix
///   lengths, never a fixed `/24`). An advertised name that is neither (an `--address` override)
///   could be any of them, so every LAN interface's prefixes.
/// - Always `127.0.0.1,::1`, for the helper's own self-test.
public enum FromList {
    public static let tailnet = ["100.64.0.0/10", "fd7a:115c:a1e0::/48"]
    public static let loopback = ["127.0.0.1", "::1"]

    public static func build(advertised: [String], interfaces: [NetInterface]) -> [String] {
        var out: [String] = []
        func add(_ s: String) { if !out.contains(s) { out.append(s) } }

        if advertised.contains(where: { Discovery.isTailnet($0) }) { tailnet.forEach(add) }
        let lan = interfaces.filter(\.isLAN)
        var names: [String] = []
        for address in advertised where !Discovery.isTailnet(address) {
            let bare = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if let ip = IPAddress(bare.split(separator: "%").first.map(String.init) ?? bare) {
                names += lan.filter { $0.address == ip }.map(\.name)
            } else {
                names += lan.map(\.name)
            }
        }
        for interface in lan where names.contains(interface.name) { add(interface.network) }
        loopback.forEach(add)
        return out
    }
}

/// The addresses a code lists, in the order the phone tries them: the tailnet's MagicDNS name,
/// then the tailnet IPv4 address, then LAN IPv4 addresses, at most four (`PairingCode` allows
/// 1-4). The tailnet's IPv6 address isn't listed: the name resolves to it. LAN IPv6 addresses
/// aren't either: they are usually temporary (privacy) addresses.
public enum AddressList {
    public static let maxCount = 4

    public static func collect(magicDNSName: String?, interfaces: [NetInterface]) -> [String] {
        var out: [String] = []
        func add(_ s: String) { if !out.contains(s), Discovery.keyscanArgv(s) != nil { out.append(s) } }
        if let name = magicDNSName { add(name.hasSuffix(".") ? String(name.dropLast()) : name) }
        for i in interfaces where i.isUp && i.address.isV4 && i.address.isTailnet { add(i.address.description) }
        for i in interfaces where i.isLAN && i.address.isV4 { add(i.address.description) }
        return Array(out.prefix(maxCount))
    }

    /// `--address` values, each through `keyscanArgv`'s allowlist.
    public static func override(_ addresses: [String]) throws -> [String] {
        guard (1...maxCount).contains(addresses.count) else {
            throw PairRefusal("Give between 1 and \(maxCount) --address values")
        }
        for address in addresses where address != address.trimmingCharacters(in: .whitespaces) || Discovery.keyscanArgv(address) == nil {
            throw PairRefusal("--address \(address.debugDescription) isn't a host name or IP address")
        }
        return addresses
    }

    /// The MagicDNS name from `tailscale status --json` (`Self.DNSName`), if Tailscale is there.
    public static func magicDNSName(runner: (String, [String]) -> String? = Shell.output) -> String? {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale",
                          "/usr/local/bin/tailscale", "/usr/bin/tailscale"]
        guard let tool = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
              let json = runner(tool, ["status", "--json"]),
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let me = object["Self"] as? [String: Any], let name = me["DNSName"] as? String, !name.isEmpty else { return nil }
        return name.hasSuffix(".") ? String(name.dropLast()) : name
    }
}

/// Tailscale SSH answers on the tailnet address in place of the machine's sshd, with its own
/// host key. The phone would pin the key in the code and then meet Tailscale's: a false "someone
/// may be between you" warning. So each tailnet address gets one connection that reads only the
/// server's banner, and an address where `SSH-2.0-Tailscale` answers is dropped.
public enum TailscaleSSHCheck {
    /// The addresses to keep, and the ones dropped. `banner` reads one address's first line.
    ///
    /// A tailnet *name* whose banner can't be read (this Mac may not resolve its own MagicDNS
    /// name while the phone does) is dropped too when Tailscale SSH answered on a tailnet IP: the
    /// name would lead the phone to the same Tailscale SSH.
    public static func filter(_ addresses: [String], port: Int,
                              banner: (String, Int) -> String? = { readBanner(host: $0, port: $1) }) -> (kept: [String], dropped: [String]) {
        var seen: [String: String?] = [:]
        for address in addresses where Discovery.isTailnet(address) { seen[address] = banner(address, port) }
        func isTailscale(_ address: String) -> Bool { seen[address]??.hasPrefix("SSH-2.0-Tailscale") == true }
        let tailscaleOnAnIP = addresses.contains { IPAddress($0.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) != nil && isTailscale($0) }
        var kept: [String] = [], dropped: [String] = []
        for address in addresses {
            let unreadName = seen[address].map { $0 == nil } == true
                && IPAddress(address.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) == nil
            if isTailscale(address) || (unreadName && tailscaleOnAnIP) {
                dropped.append(address)
            } else {
                kept.append(address)
            }
        }
        return (kept, dropped)
    }

    /// The first line the server at `host:port` sends, read with a short timeout; nil if it
    /// can't be reached. Sends nothing.
    public static func readBanner(host: String, port: Int, timeout: TimeInterval = 3) -> String? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard getaddrinfo(bare, String(port), &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(result) }
        for entry in sequence(first: first, next: { $0.pointee.ai_next }) {
            let ai = entry.pointee
            let fd = socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let deadline = Date().addingTimeInterval(timeout)
            if connect(fd, ai.ai_addr, ai.ai_addrlen) != 0 {
                guard errno == EINPROGRESS else { continue }
                var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                guard poll(&p, 1, Int32(timeout * 1000)) == 1 else { continue }
                var err: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
                guard err == 0 else { continue }
            }
            var line = Data()
            while line.count < 256, !line.contains(0x0A) {
                let left = deadline.timeIntervalSinceNow
                guard left > 0, Posix.waitReadable(fd, milliseconds: Int32(left * 1000)),
                      let chunk = Posix.read(fd, max: 256 - line.count), !chunk.isEmpty else { break }
                line.append(chunk)
            }
            guard !line.isEmpty else { continue }
            let text = String(decoding: line.prefix { $0 != 0x0A && $0 != 0x0D }, as: UTF8.self)
            return text
        }
        return nil
    }
}
