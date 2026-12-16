import Foundation

/// Adding the machines a connected core knows: the phone's key goes on through that core.
public enum Discovery {
    /// ".example.ts.net" for "studio.example.ts.net"; empty for a bare name or an IP address.
    public static func domainSuffix(of host: String) -> String {
        guard host.rangeOfCharacter(from: .letters) != nil, !host.contains(":"),
              let dot = host.firstIndex(of: ".") else { return "" }
        return String(host[dot...])
    }

    /// A machine's short name: "studio" for "studio.example.ts.net" (an IP address stays whole).
    public static func shortName(_ host: String) -> String {
        guard host.rangeOfCharacter(from: .letters) != nil, !host.contains(":") else { return host }
        return host.split(separator: ".").first.map(String.init) ?? host
    }

    /// The machines a connected core knows (`machine.list` names) that this phone hasn't added
    /// yet, sorted: what's worth offering, so setting up one machine by hand is enough.
    ///
    /// A machine counts as added by its short host name or by its core's own name (`addedCores`,
    /// from `hello`), so one added by IP address isn't offered again; case doesn't matter.
    public static func unadded(known: [String], addedHosts: [String], addedCores: [String] = [], via: String,
                               viaCore: String? = nil) -> [String] {
        let have = Set((addedHosts.map(shortName) + addedCores + [shortName(via)] + [viaCore].compactMap { $0 })
            .map { $0.lowercased() })
        let fresh = known.filter { !$0.isEmpty && !have.contains($0.lowercased()) }
        return Array(Set(fresh)).sorted()
    }

    /// The phone's public keys as authorized_keys lines that can only run `hc connect`.
    public static func restrictedLines(_ lines: String) -> [String] {
        lines.split(separator: "\n").map { "restrict,command=\"exec $SHELL -lc 'exec hc connect'\" " + $0 }
    }

    /// Adds the lines on stdin to authorized_keys (only those missing), then reports the login
    /// name and the ed25519 host key. Never removes or rewrites a line.
    public static let authorizeScript = """
    set -e
    umask 077
    mkdir -p "$HOME/.ssh"
    ak="$HOME/.ssh/authorized_keys"
    if [ -L "$ak" ]; then echo "authorized_keys is a symlink; add the key by hand" >&2; exit 3; fi
    touch "$ak"
    # A last line without its newline would swallow the first appended key.
    if [ -s "$ak" ] && [ -n "$(tail -c1 "$ak")" ]; then echo >> "$ak"; fi
    added=0
    while IFS= read -r l; do
      [ -n "$l" ] || continue
      grep -qxF -- "$l" "$ak" || { printf '%s\\n' "$l" >> "$ak"; added=$((added+1)); }
    done
    chmod 600 "$ak"
    echo "user=$(id -un)"
    echo "added=$added"
    f="${HERDR_HOST_KEY_FILE:-/etc/ssh/ssh_host_ed25519_key.pub}"
    if [ -r "$f" ]; then echo "hostkey=$(cut -d' ' -f1,2 "$f")"; fi
    """

    /// The `machine.exec` argv that asks `address` for its ed25519 host key, run on the core the
    /// phone already trusts. A machine using Tailscale SSH answers on its tailnet address with
    /// Tailscale's own host key, not the one in /etc/ssh. An argv, not a line: the address never
    /// meets a shell, and `--` keeps it from being read as an option. nil for an address with
    /// anything but host-name and IP characters.
    public static func keyscanArgv(_ address: String) -> [String]? {
        let address = address.trimmingCharacters(in: .whitespaces)
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-[]%")
        guard !address.isEmpty, !address.hasPrefix("-"), address.allSatisfy(allowed.contains) else { return nil }
        return ["ssh-keyscan", "-T", "5", "-t", "ed25519", "--", address]
    }

    /// What ssh-keyscan saw: the host key in the phone's pinned form (`type base64`, the first
    /// of a type the phone accepts) and whether the server said it is Tailscale SSH (the
    /// `# host:22 SSH-2.0-Tailscale` comment, which ssh-keyscan writes to stderr).
    public struct Scan: Equatable, Sendable {
        public var key: String?
        public var tailscale: Bool
        public init(key: String?, tailscale: Bool) {
            self.key = key
            self.tailscale = tailscale
        }
    }

    public static func scan(stdout: String, stderr: String = "") -> Scan {
        var key: String?
        var tailscale = false
        for line in (stdout + "\n" + stderr).split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if fields.first == "#" {
                if fields.contains(where: { $0.hasPrefix("SSH-2.0-Tailscale") }) { tailscale = true }
                continue
            }
            guard key == nil, fields.count >= 3, !fields[0].hasPrefix("#"),
                  SSHTransport.hostKeyAlgorithms.contains(fields[1]),
                  Data(base64Encoded: fields[2]) != nil else { continue }
            key = fields[1] + " " + fields[2]
        }
        return Scan(key: key, tailscale: tailscale)
    }

    /// Whether the core reaches `address` over the tailnet (a MagicDNS `.ts.net` name, an IPv4
    /// address in 100.64.0.0/10 or Tailscale's fd7a:115c:a1e0::/48), where WireGuard
    /// authenticates the far end, so a scan there can't be answered by someone on the path.
    public static func isTailnet(_ address: String) -> Bool {
        var a = address.trimmingCharacters(in: .whitespaces).lowercased()
        a = a.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if a.hasSuffix(".") { a.removeLast() }
        if a.hasSuffix(".ts.net") { return true }
        if a.hasPrefix("fd7a:115c:a1e0:") { return true }
        let o = a.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        return o.count == 4 && a.split(separator: ".").count == 4 && o[0] == 100 && (64...127).contains(o[1])
    }

    /// Which host key to pin for a discovered machine.
    public enum Pin: Equatable, Sendable {
        /// Pin this one (nil: none known; the first connection pins what it sees).
        case key(String?)
        /// The key at the address isn't the machine's own and nothing says why: refuse.
        case differs(file: String, scanned: String)
    }

    /// The key from the machine's sshd (learned over the trusted core) is the default. The
    /// scanned key only replaces it when the scan clearly reached Tailscale SSH over the
    /// tailnet (its banner, at a tailnet address): anything else that differs could be someone
    /// answering the scan on the way, so the add is refused rather than pinning their key.
    public static func pin(file: String?, scan: Scan, address: String) -> Pin {
        guard let scanned = scan.key, scanned != file else { return .key(file) }
        if scan.tailscale && isTailnet(address) { return .key(scanned) }
        guard let file else { return .key(nil) }
        return .differs(file: file, scanned: scanned)
    }

    /// `machine.exec`'s stdout or stderr as text (it comes base64).
    public static func execText(_ result: JSONValue, _ stream: String) -> String {
        result[stream]?.string.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The `key=value` lines the script printed.
    public static func facts(_ output: String) -> [String: String] {
        var facts: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { facts[parts[0]] = parts[1] }
        }
        return facts
    }
}
