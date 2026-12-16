import Crypto
import Foundation
import NIOSSH
import Testing
@testable import HerdrKit

/// Against a real sshd and the real herdr-core: SSH in, run `hc connect`, talk to it.
/// Set HERDR_SSH_TEST_DIR to a directory whose `authorized_keys` that sshd reads
/// and HERDR_SSH_TEST_PORT to its port. Read-only: it never types into a terminal.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDR_SSH_TEST_DIR"] != nil))
struct LiveSSHTests {
    let env = ProcessInfo.processInfo.environment

    func address(hostKey: String? = nil) -> MachineAddress {
        MachineAddress(host: "127.0.0.1", port: Int(env["HERDR_SSH_TEST_PORT"] ?? "2299")!,
                       user: NSUserName(), hostKey: hostKey)
    }

    func authorize(_ key: NIOSSHPrivateKey) throws {
        let dir = URL(fileURLWithPath: env["HERDR_SSH_TEST_DIR"]!)
        let line = SSHTransport.authorizedKeyLine(for: key, comment: "herdrkit-test") + "\n"
        try line.write(to: dir.appendingPathComponent("authorized_keys"), atomically: true, encoding: .utf8)
    }

    @Test func helloAndSnapshotOverSSH() async throws {
        let key = NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey())
        try authorize(key)
        let pinned = Pinned()
        let transport = try await SSHTransport.connect(to: address(), keys: [key]) { pinned.value = $0 }
        #expect(pinned.value?.hasPrefix("ssh-ed25519 ") == true)

        let client = RPCClient(transport: transport)
        let hello = try await client.hello()
        #expect(hello.methods.contains("terminal.keys"))
        await client.close()

        // Second connection over a separate SSH session: the event feed.
        let feed = RPCClient(transport: try await SSHTransport.connect(to: address(hostKey: pinned.value), keys: [key]))
        let (snapshot, _) = try await feed.subscribe()
        #expect(!snapshot.terminals.isEmpty)
        await feed.close()
    }

    @Test func aChangedHostKeyIsRefused() async throws {
        let key = NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey())
        try authorize(key)
        let fake = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)
        await #expect(throws: SSHError.self) {
            _ = try await SSHTransport.connect(to: address(hostKey: fake), keys: [key])
        }
    }

    /// Set HERDR_SSH_CLASSIC_PORT to an sshd offering only classical key exchange.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HERDR_SSH_CLASSIC_PORT"] != nil))
    func aServerWithoutPostQuantumKeyExchangeIsRefused() async throws {
        let key = NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey())
        try authorize(key)
        var classic = address()
        classic.port = Int(env["HERDR_SSH_CLASSIC_PORT"]!)!
        await #expect(throws: SSHError.noCommonAlgorithm) {
            _ = try await SSHTransport.connect(to: classic, keys: [key])
        }
    }

    /// Set HERDR_SSH_FULLPQ_PORT to an sshd taking only mlkem768x25519 and ML-DSA-44+Ed25519 keys.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HERDR_SSH_FULLPQ_PORT"] != nil))
    func postQuantumLoginKeyIsAcceptedByOpenSSH() async throws {
        let key = NIOSSHPrivateKey(custom: try MLDSA44Ed25519Key())
        try authorize(key)
        var fullPQ = address()
        fullPQ.port = Int(env["HERDR_SSH_FULLPQ_PORT"]!)!
        let client = RPCClient(transport: try await SSHTransport.connect(to: fullPQ, keys: [key]))
        let hello = try await client.hello()
        #expect(hello.features.contains("events"))
        await client.close()
    }

    /// A server that doesn't take ML-DSA keys (default OpenSSH 10.5, or 10.3) refuses the
    /// post-quantum key and accepts the P-384 one offered after it.
    @Test func theP384KeyIsOfferedWhenTheMLDSAKeyIsRefused() async throws {
        let mldsa = NIOSSHPrivateKey(custom: try MLDSA44Ed25519Key())
        let p384 = NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey())
        try authorize(p384)
        let client = RPCClient(transport: try await SSHTransport.connect(to: address(), keys: [mldsa, p384]))
        #expect(try await client.hello().features.contains("events"))
        await client.close()
    }

    @Test func anUnknownKeyIsNotAuthorized() async throws {
        try authorize(NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey()))
        let stranger = NIOSSHPrivateKey(p384Key: P384.Signing.PrivateKey())
        await #expect(throws: SSHError.notAuthorized) {
            _ = try await SSHTransport.connect(to: address(), keys: [stranger])
        }
    }
}

final class Pinned: @unchecked Sendable {
    var value: String?
}
