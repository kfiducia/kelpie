import Foundation
import Testing
@testable import HerdrKit

/// A scripted bootstrap session: records what the phone writes, answers when told.
final class FakePairingPipe: ByteTransport, @unchecked Sendable {
    let chunks: AsyncThrowingStream<Data, Error>
    private let sink: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var _written = Data()
    private var _closed = false
    /// Called with each write, to answer it.
    var onWrite: @Sendable (FakePairingPipe, Data) -> Void = { _, _ in }

    var written: String { lock.withLock { String(decoding: _written, as: UTF8.self) } }
    var closed: Bool { lock.withLock { _closed } }

    init() { (chunks, sink) = AsyncThrowingStream<Data, Error>.makeStream() }

    func say(_ text: String) { sink.yield(Data(text.utf8)) }
    func hangUp() { sink.finish() }

    func write(_ bytes: Data) async throws {
        lock.withLock { _written.append(bytes) }
        onWrite(self, bytes)
    }

    func close() async {
        lock.withLock { _closed = true }
        sink.finish()
    }
}

/// Addresses that don't answer, answer with another key, refuse the key, or open a pipe.
final class FakePairingConnector: PairingConnector, @unchecked Sendable {
    enum Behaviour {
        case unreachable, refused, incompatible
        case otherKey(String)
        case answer(FakePairingPipe)
    }

    private let lock = NSLock()
    private let behaviours: [String: Behaviour]
    private var _tried: [String] = []
    private var _keys: [String] = []
    var tried: [String] { lock.withLock { _tried } }
    /// The host key each connection pinned.
    var pinned: [String] { lock.withLock { _keys } }

    init(_ behaviours: [String: Behaviour]) { self.behaviours = behaviours }

    func connect(to address: MachineAddress, key: NIOSSHPrivateKey, timeouts: PairingClient.Timeouts) async throws -> any ByteTransport {
        lock.withLock {
            _tried.append(address.host)
            _keys.append(address.hostKey ?? "none")
        }
        switch behaviours[address.host] ?? .unreachable {
        case .unreachable: throw PairingConnectFailure.unreachable("no route")
        case .refused: throw SSHError.notAuthorized
        case .incompatible: throw SSHError.noCommonAlgorithm
        case .otherKey(let got): throw SSHError.hostKeyChanged(expected: address.hostKey ?? "", got: got)
        case .answer(let pipe): return pipe
        }
    }
}

private let fastTimeouts = PairingClient.Timeouts(connect: .milliseconds(50), handshake: .milliseconds(100),
                                                   held: .milliseconds(300), outcome: .milliseconds(300))
private let nonce = Data(repeating: 7, count: 16)
private let held = "KELPIE-PAIR-HELD " + Base64URL.encode(nonce) + "\n"

/// A code with a random seed (so wiping shows), at documentation addresses.
private func freshCode(_ addresses: [String] = ["workbench.example.ts.net", "192.0.2.10"]) throws -> PairingCode {
    let hk = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)
    return try PairingCode(name: "workbench", addresses: addresses, port: 22, user: "person", hostKey: hk,
                           id: "AAAAAAAAAAAAAAAAAAAAAA", seed: SecretBytes.random(count: 32), expires: 1_797_604_320)
}

private func client(_ code: PairingCode, _ connector: FakePairingConnector, lines: String? = nil) throws -> PairingClient {
    let phone = try phoneLines(comment: "kelpie-phone")
    return try PairingClient(code: code, publicLines: lines ?? phone.hybrid + "\n" + phone.p384, phoneName: "Phone of A. Person",
                             deviceName: "Zoë's iPhone", connector: connector, timeouts: fastTimeouts,
                             now: { 1_797_604_200 })
}

/// A pipe that answers the offer with stray shell output and `HELD`, then `then` once the code is shown.
private func answering(_ then: String?) -> (FakePairingPipe, @Sendable (PairingClient.Progress) -> Void) {
    let pipe = FakePairingPipe()
    pipe.onWrite = { pipe, _ in pipe.say("Last login: somewhere\r\nwelcome from .zshenv\n" + held) }
    return (pipe, { progress in if case .confirm = progress, let then { pipe.say(then) } })
}

private func failure(_ body: () async throws -> some Any) async -> Error? {
    do { _ = try await body(); return nil } catch { return error }
}

@Suite struct PairingClientTests {
    @Test func pairsAndShowsTheCodeBothEndsCompute() async throws {
        let code = try freshCode()
        let (pipe, then) = answering("KELPIE-PAIR-OK user=person added=2 core=abc\n")
        let connector = FakePairingConnector(["workbench.example.ts.net": .answer(pipe)])
        let pairing = try client(code, connector)
        let shown = Shown()
        let paired = try await pairing.run { shown.add($0); then($0) }

        #expect(paired == PairingClient.Paired(address: "workbench.example.ts.net", added: 2))
        #expect(connector.pinned == [code.hostKey])
        // The offer: the phone's public lines, comment folded to ASCII, the name sanitized.
        let offer = try PairingOffer.parse(Data(pipe.written.utf8))
        #expect(offer.name == "Phone of A. Person")
        #expect(offer.keys.allSatisfy { $0.hasSuffix(" kelpie-zoes-iphone") || $0.hasSuffix(" kelpie-zoesiphone") })
        let sas = PairingSAS.code(code, offer: offer, nonce: nonce)
        #expect(shown.all == [.connecting(address: "workbench.example.ts.net"), .offered(address: "workbench.example.ts.net"),
                              .confirm(sas: sas, address: "workbench.example.ts.net")])
        #expect(pipe.closed)
        #expect(code.seed.isZero)
    }

    @Test func aDifferentHostKeyStopsAtOnce() async throws {
        let code = try freshCode()
        let other = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)
        let (pipe, _) = answering(nil)
        let connector = FakePairingConnector(["workbench.example.ts.net": .otherKey(other), "192.0.2.10": .answer(pipe)])
        let error = await failure { try await client(code, connector).run() }
        #expect(error as? PairingFailure == .hostKeyMismatch(address: "workbench.example.ts.net", expected: code.hostKey, got: other))
        #expect(connector.tried == ["workbench.example.ts.net"])
        #expect(pipe.written.isEmpty)
        #expect(code.seed.isZero)
        let message = (error as! PairingFailure).message(name: "workbench")
        #expect(message.hasPrefix("workbench.example.ts.net answered with a different host key"))
        #expect(!message.contains(code.hostKey))
    }

    @Test func anAddressThatDoesntAnswerMovesOnToTheNext() async throws {
        let code = try freshCode()
        let (pipe, then) = answering("KELPIE-PAIR-OK user=person added=1\n")
        let connector = FakePairingConnector(["192.0.2.10": .answer(pipe)])
        let paired = try await client(code, connector).run(progress: then)
        #expect(paired.address == "192.0.2.10")
        #expect(connector.tried == ["workbench.example.ts.net", "192.0.2.10"])
    }

    @Test func noAddressAnswering() async throws {
        let code = try freshCode()
        let connector = FakePairingConnector([:])
        let error = await failure { try await client(code, connector).run() }
        guard case .unreachable(let why) = error as? PairingFailure else { Issue.record("\(String(describing: error))"); return }
        #expect(why.count == 2)
        #expect(code.seed.isZero)
    }

    @Test func aRefusedBootstrapKeyStopsAndNamesNoFrom() async throws {
        let code = try freshCode()
        let connector = FakePairingConnector(["workbench.example.ts.net": .refused])
        let error = await failure { try await client(code, connector).run() }
        #expect(error as? PairingFailure == .refused(address: "workbench.example.ts.net"))
        #expect(connector.tried == ["workbench.example.ts.net"])
        #expect((error as! PairingFailure).message(name: "workbench")
            == "workbench refused the pairing code. Nothing was added. If the machine is asking for a code, someone else used this one first: decline there. "
                + "If this code was already used or has run out, press n on the machine for a new one. "
                + "Otherwise, if you reach it through a subnet router or another network, run kelpie-pair --no-from.")
    }

    /// sshd refusing a code whose `exp` has passed (the phone's clock still inside the skew, so it
    /// tried): it ran out, so say so, not `--no-from`.
    @Test func aRefusalPastExpSaysExpired() async throws {
        let code = try freshCode()
        let connector = FakePairingConnector(["workbench.example.ts.net": .refused])
        let phone = try phoneLines(comment: "kelpie-phone")
        let late = try PairingClient(code: code, publicLines: phone.hybrid + "\n" + phone.p384, phoneName: "Phone of A. Person",
                                     deviceName: "Phone", connector: connector, timeouts: fastTimeouts,
                                     now: { code.expires + 10 })
        let error = await failure { try await late.run() }
        #expect(error as? PairingFailure == .expired)
        #expect(connector.tried == ["workbench.example.ts.net"], "inside the skew it did try")
        #expect((error as! PairingFailure).message(name: "workbench").contains("expired"))
    }

    @Test func anIncompatibleServerStops() async throws {
        let connector = FakePairingConnector(["workbench.example.ts.net": .incompatible])
        let error = await failure { try await client(try freshCode(), connector).run() }
        #expect(error as? PairingFailure == .noCommonAlgorithm(address: "workbench.example.ts.net"))
    }

    @Test func aClosedSessionBeforeHeld() async throws {
        let pipe = FakePairingPipe()
        pipe.onWrite = { pipe, _ in pipe.say("only junk\n"); pipe.hangUp() }
        let error = await failure { try await client(try freshCode(), FakePairingConnector(["workbench.example.ts.net": .answer(pipe)])).run() }
        #expect(error as? PairingFailure == .protocolError(.closedEarly))
    }

    @Test func noHeldInTime() async throws {
        let pipe = FakePairingPipe()
        let code = try freshCode()
        let error = await failure { try await client(code, FakePairingConnector(["workbench.example.ts.net": .answer(pipe)])).run() }
        #expect(error as? PairingFailure == .noAnswer(.held))
        #expect(pipe.closed)
        #expect(code.seed.isZero)
    }

    @Test func noOutcomeInTime() async throws {
        let (pipe, then) = answering(nil)
        let error = await failure { try await client(try freshCode(), FakePairingConnector(["workbench.example.ts.net": .answer(pipe)])).run(progress: then) }
        #expect(error as? PairingFailure == .noAnswer(.outcome))
        #expect(pipe.closed)
    }

    @Test func okMustNameTheCodesUser() async throws {
        for (reply, expected) in [("KELPIE-PAIR-OK added=1\n", PairingFailure.protocolError(.malformed)),
                                  ("KELPIE-PAIR-OK user=someone added=1\n", .protocolError(.userMismatch))] {
            let (pipe, then) = answering(reply)
            let error = await failure { try await client(try freshCode(), FakePairingConnector(["workbench.example.ts.net": .answer(pipe)])).run(progress: then) }
            #expect(error as? PairingFailure == expected)
        }
    }

    @Test func eachMachineRefusal() async throws {
        for code in PairingReply.Code.allCases {
            // After HELD, and before it (the machine may refuse the offer outright).
            for early in [false, true] {
                let pipe = FakePairingPipe()
                pipe.onWrite = { pipe, _ in pipe.say(early ? "KELPIE-PAIR-ERR \(code.rawValue)\n" : held) }
                let then: @Sendable (PairingClient.Progress) -> Void = { if case .confirm = $0 { pipe.say("KELPIE-PAIR-ERR \(code.rawValue)\n") } }
                let error = await failure { try await client(try freshCode(), FakePairingConnector(["workbench.example.ts.net": .answer(pipe)])).run(progress: then) }
                let pairing = try #require(error as? PairingFailure)
                #expect(pairing == .machine(code))
                #expect(pairing.usedByAnother == (code == .used || code == .unknownPairing))
            }
        }
        #expect(PairingFailure.machine(.used).message(name: "workbench")
            == "Someone else used this code first. Nothing was added. Decline on the machine, then run kelpie-pair again.")
    }

    @Test func cancellingClosesTheChannelAndWipesTheSeed() async throws {
        let code = try freshCode()
        let (pipe, _) = answering(nil)
        let pairing = try client(code, FakePairingConnector(["workbench.example.ts.net": .answer(pipe)]))
        let shown = Shown()
        let task = Task { try await pairing.run { shown.add($0) } }
        while !shown.all.contains(where: { if case .confirm = $0 { true } else { false } }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        let error = await failure { try await task.value }
        #expect(error is CancellationError)
        #expect(pipe.closed)
        #expect(code.seed.isZero)
    }

    @Test func anExpiredCodeConnectsNowhere() async throws {
        let code = try freshCode()
        let connector = FakePairingConnector([:])
        let pairing = try PairingClient(code: code, publicLines: try phoneLines().p384, phoneName: "p", deviceName: "p",
                                        connector: connector, timeouts: fastTimeouts, now: { 1_797_604_320 + 301 })
        let error = await failure { try await pairing.run() }
        #expect(error as? PairingFailure == .expired)
        #expect(connector.tried.isEmpty)
        #expect(code.seed.isZero)
    }

    @Test func refusesLinesThatArentThePhonesKeys() throws {
        let code = try freshCode()
        #expect(throws: PairingFailure.keyNotReady) {
            try PairingClient(code: code, publicLines: "ssh-rsa AAAA x", phoneName: "p", deviceName: "p", connector: FakePairingConnector([:]))
        }
        #expect(code.seed.isZero)
    }
}

final class Shown: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [PairingClient.Progress] = []
    var all: [PairingClient.Progress] { lock.withLock { items } }
    func add(_ p: PairingClient.Progress) { lock.withLock { items.append(p) } }
}

@Suite struct PairingScreenTests {
    @Test func theScannerReactsOnlyToPairingCodes() {
        #expect(PairingScreen.isCandidate("KELPIE-PAIR:1:abc"))
        #expect(PairingScreen.isCandidate("  KELPIE-PAIR:2:abc\n"))
        #expect(!PairingScreen.isCandidate("https://example.com/KELPIE-PAIR:1:abc"))
        #expect(!PairingScreen.isCandidate("kelpie-pair:1:abc"))
    }

    @Test func readsAValidCodeAndRefusesTheRest() throws {
        let code = try freshCode()
        let text = code.encoded()
        guard case .success(let read) = PairingScreen.read(text, now: 1_797_604_200) else { Issue.record("not read"); return }
        #expect(read.id == code.id)
        func refusal(_ result: Result<PairingCode, PairingScreen.Refusal>) -> PairingScreen.Refusal? {
            if case .failure(let why) = result { why } else { nil }
        }
        #expect(refusal(PairingScreen.read("KELPIE-PAIR:1:nonsense", now: 0)) == .notACode)
        #expect(refusal(PairingScreen.read(text, now: 1_797_604_320 + 301)) == .expired)
        #expect(PairingScreen.Refusal.notACode.message == "This isn't a Kelpie pairing code.")
    }

    @Test func saysWhatWillHappen() throws {
        let code = try freshCode()
        #expect(PairingScreen.question(code, now: 1_797_604_320 - 92)
            == "Add workbench (person@workbench.example.ts.net)? The code expires in 1:32.")
        #expect(PairingScreen.gives(code) == "workbench will get this phone's alerts and can show you its agents.")
        #expect(PairingScreen.countdown(0) == "0:00")
        #expect(PairingScreen.countdown(-5) == "0:00")
        #expect(PairingScreen.countdown(120) == "2:00")
        #expect(PairingScreen.typeThis(482_913) == "Type 482 913 on the machine.")
        #expect(PairingScreen.typeThis(7) == "Type 000 007 on the machine.")
    }

    @Test func turnsThePlanIntoASteps() throws {
        #expect(PairingScreen.step(.add(host: "a"), name: "w") == .proceed(host: "a"))
        #expect(PairingScreen.step(.reEnroll(host: "b"), name: "w") == .proceed(host: "b"))
        guard case .refuse(let words) = PairingScreen.step(.refuseDifferentKey(host: "192.0.2.10", pinned: "ssh-ed25519 AAAA"), name: "w") else {
            Issue.record("not refused"); return
        }
        #expect(words.contains("remove 192.0.2.10"))
        #expect(!words.contains("AAAA"))
        guard case .askReplace(let hosts, let message) = PairingScreen.step(.warnDuplicate(hosts: ["192.0.2.10"]), name: "w") else {
            Issue.record("not asked"); return
        }
        #expect(hosts == ["192.0.2.10"])
        #expect(message.contains("Replace that entry"))
    }

    @Test func saysPairedOnlyForARealLogin() {
        #expect(PairingScreen.FirstLogin.connected.message(name: "studio") == "Paired with studio.")
        #expect(PairingScreen.FirstLogin.notAuthorized.message(name: "studio")
            == "studio added this phone's key, but its SSH server refused it. Check PubkeyAcceptedAlgorithms.")
        #expect(PairingScreen.FirstLogin.keyProblem("The key won't open.").message(name: "studio") == "The key won't open.")
    }
}

/// The real connector's one decision: which failures move on to the next address. No sshd needed.
@Suite struct SSHPairingConnectorTests {
    private let timeouts = PairingClient.Timeouts(connect: .seconds(2), handshake: .milliseconds(700),
                                                  held: .seconds(1), outcome: .seconds(1))

    private func target(port: Int) -> MachineAddress {
        MachineAddress(host: "127.0.0.1", port: port, user: "person",
                       hostKey: String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey))
    }

    private func connect(port: Int) async -> Error? {
        await failure { try await SSHPairingConnector().connect(to: target(port: port), key: NIOSSHPrivateKey(ed25519Key: .init()), timeouts: timeouts) }
    }

    @Test func aClosedPortIsUnreachable() async throws {
        let listener = try LocalListener()
        let port = listener.port
        listener.close()
        let error = await connect(port: port)
        guard case .unreachable = error as? PairingConnectFailure else { Issue.record("\(String(describing: error))"); return }
    }

    @Test func aListenerThatNeverSpeaksIsUnreachable() async throws {
        // The kernel completes the TCP handshake from the backlog; nothing ever sends a banner.
        let listener = try LocalListener()
        defer { listener.close() }
        let started = ContinuousClock.now
        let error = await connect(port: listener.port)
        guard case .unreachable = error as? PairingConnectFailure else { Issue.record("\(String(describing: error))"); return }
        #expect(ContinuousClock.now - started < .seconds(5))
    }
}

/// A TCP listener on 127.0.0.1 that never accepts.
private final class LocalListener {
    let fd: Int32
    let port: Int

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() { Darwin.close(fd) }
}
