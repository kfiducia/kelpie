import Foundation
import NIOCore
import NIOSSH
import NIOTransportServices
import Network

/// Where a phone reaches one machine's herdr-core.
public struct MachineAddress: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public var user: String
    /// The command that speaks the API on stdin/stdout. A login shell finds
    /// `hc` the way the person's terminal does.
    public var command: String
    /// The server's host key, pinned on first connect (OpenSSH format).
    public var hostKey: String?

    public init(host: String, port: Int = 22, user: String, command: String = "exec $SHELL -lc 'exec hc connect'", hostKey: String? = nil) {
        self.host = host
        self.port = port
        self.user = user
        self.command = command
        self.hostKey = hostKey
    }
}

public enum SSHError: Error, Equatable, Sendable {
    /// The server's host key isn't the one pinned for this machine.
    case hostKeyChanged(expected: String, got: String)
    /// The server refused the phone's key.
    case notAuthorized
    /// The server offers no algorithm the phone accepts: most likely no
    /// post-quantum key exchange (mlkem768x25519 needs OpenSSH 9.9 or later).
    case noCommonAlgorithm
    case channelFailed
}

/// SSH to a machine and run `hc connect` there: one `LineTransport` per call.
///
/// Post-quantum only: the key exchange must be mlkem768x25519-sha256, and P-256
/// (ecdsa-sha2-nistp256) is refused as a host key.
public final class SSHTransport: LineTransport, ByteTransport, @unchecked Sendable {
    /// Key exchanges the phone offers. No classical fallback.
    public static let keyExchangeAlgorithms = ["mlkem768x25519-sha256"]
    /// Host key types the phone accepts, strongest first. No P-256.
    public static let hostKeyAlgorithms = ["ssh-ed25519", "ecdsa-sha2-nistp521", "ecdsa-sha2-nistp384"]

    /// Raw stdout of the command, as it arrives. Read this or `lines`, not both.
    public let chunks: AsyncThrowingStream<Data, Error>
    /// stdout split into lines (plain-mode JSON-RPC).
    public var lines: AsyncThrowingStream<Data, Error> { LineSplitter.lines(of: chunks) }
    private let child: Channel
    private let connection: Channel

    private init(connection: Channel, child: Channel, chunks: AsyncThrowingStream<Data, Error>) {
        self.connection = connection
        self.child = child
        self.chunks = chunks
    }

    /// Connects and starts the command.
    ///
    /// - Parameters:
    ///   - connectTimeout: how long the TCP connection may take.
    ///   - seenHostKey: called with the server's host key (OpenSSH format) when
    ///     `address.hostKey` is nil, so the caller can pin it.
    ///   - reachedServer: called once the TCP connection is up, before the SSH handshake: a
    ///     failure before it means the address didn't answer at all (pairing then tries the next).
    public static func connect(
        to address: MachineAddress,
        keys: [NIOSSHPrivateKey],
        connectTimeout: TimeAmount = .seconds(10),
        seenHostKey: @escaping @Sendable (String) -> Void = { _ in },
        reachedServer: @escaping @Sendable () -> Void = {}
    ) async throws -> SSHTransport {
        let group = NIOTSEventLoopGroup.singleton
        let (chunks, sink) = AsyncThrowingStream<Data, Error>.makeStream()
        let userAuth = KeyAuth(user: address.user, keys: keys)
        let hostAuth = PinnedHostKey(pinned: address.hostKey, seen: seenHostKey)
        let firstError = CloseOnError()

        let connection = try await NIOTSConnectionBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    var config = SSHClientConfiguration(userAuthDelegate: userAuth, serverAuthDelegate: hostAuth)
                    config.keyExchangeAlgorithms = SSHTransport.keyExchangeAlgorithms
                    config.serverHostKeyAlgorithms = SSHTransport.hostKeyAlgorithms(pinned: address.hostKey)
                    let ssh = NIOSSHHandler(
                        role: .client(config),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(firstError)
                }
            }
            .connectTimeout(connectTimeout)
            // Typing over cellular: send each keystroke now (no Nagle), and notice a dead link.
            .tcpOptions(SSHTransport.tcpOptions())
            .connect(host: address.host, port: address.port)
            .get()
        reachedServer()
        // A refused key leaves the server waiting for another offer; hang up instead.
        userAuth.onReject = { connection.close(promise: nil) }

        do {
            // The TCP connect has its own timeout, the SSH handshake has none: a server or route
            // that stops answering mid-handshake would wait for TCP to give up (minutes). Hanging
            // up on cancellation lets a caller's deadline end it and frees the socket.
            let child = try await withTaskCancellationHandler {
                try await connection.pipeline.handler(type: NIOSSHHandler.self).flatMap { ssh in
                    let promise = connection.eventLoop.makePromise(of: Channel.self)
                    ssh.createChannel(promise) { child, type in
                        guard type == .session else {
                            return child.eventLoop.makeFailedFuture(SSHError.channelFailed)
                        }
                        return child.eventLoop.makeCompletedFuture {
                            try child.pipeline.syncOperations.addHandler(ExecBytes(command: address.command, sink: sink))
                        }
                    }
                    return promise.futureResult
                }.get()
            } onCancel: {
                connection.close(promise: nil)
            }
            if Task.isCancelled {
                try? await child.close()
                throw CancellationError()
            }
            child.closeFuture.whenComplete { _ in
                sink.finish()
                connection.close(promise: nil)
            }
            return SSHTransport(connection: connection, child: child, chunks: chunks)
        } catch {
            try? await connection.close()
            // A changed host key or a refused key is the real story even if a cancel came after.
            if hostAuth.mismatch != nil { throw hostAuth.mismatch! }
            if userAuth.rejected { throw SSHError.notAuthorized }
            if Task.isCancelled { throw CancellationError() }
            // The channel error is usually just "end of file"; the cause is the first error the connection saw.
            let cause = firstError.error ?? error
            if let nio = cause as? NIOSSHError, nio.type == .keyExchangeNegotiationFailure { throw SSHError.noCommonAlgorithm }
            throw cause
        }
    }

    public func send(_ line: Data) async throws {
        try await write(line + Data([0x0A]))
    }

    public func write(_ bytes: Data) async throws {
        var buffer = child.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        try await child.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)))
    }

    static func tcpOptions() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        return tcp
    }

    public func close() async {
        try? await child.close()
        try? await connection.close()
    }

    /// The host key types to accept: once a key is pinned, only its type, so a server that
    /// later gains another host key type isn't mistaken for a changed key.
    static func hostKeyAlgorithms(pinned: String?) -> [String] {
        guard let type = pinned?.split(separator: " ").first.map(String.init), hostKeyAlgorithms.contains(type) else {
            return hostKeyAlgorithms
        }
        return [type]
    }

    /// The OpenSSH public-key line for `authorized_keys`.
    public static func authorizedKeyLine(for key: NIOSSHPrivateKey, comment: String) -> String {
        String(openSSHPublicKey: key.publicKey) + " " + comment
    }
}

// MARK: - Handlers

/// Runs the command on a session channel and passes its stdout on as it arrives.
private final class ExecBytes: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let command: String
    private let sink: AsyncThrowingStream<Data, Error>.Continuation

    init(command: String, sink: AsyncThrowingStream<Data, Error>.Continuation) {
        self.command = command
        self.sink = sink
    }

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
    }

    func channelActive(context: ChannelHandlerContext) {
        let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
        context.triggerUserOutboundEvent(exec).whenFailure { [sink] error in
            sink.finish(throwing: error)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        // stderr is the login shell's chatter; only stdout carries the API.
        guard message.type == .channel, case .byteBuffer(var bytes) = message.data,
              let chunk = bytes.readBytes(length: bytes.readableBytes), !chunk.isEmpty else { return }
        sink.yield(Data(chunk))
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is ChannelEvent, case .inputClosed = event as! ChannelEvent {
            context.close(promise: nil)
        }
        if let exit = event as? SSHChannelRequestEvent.ExitStatus, exit.exitStatus != 0 {
            sink.finish(throwing: SSHError.channelFailed)
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        sink.finish(throwing: error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        sink.finish()
        context.fireChannelInactive()
    }
}

/// Closes the connection on any error and remembers the first one.
private final class CloseOnError: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any
    private let lock = NSLock()
    private var _error: Error?
    var error: Error? { lock.withLock { _error } }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        lock.withLock { if _error == nil { _error = error } }
        context.close(promise: nil)
    }
}

/// Offers each key once, in order (the post-quantum one first; a server that doesn't know
/// its type, like OpenSSH before 10.5, just refuses it and gets the next).
private final class KeyAuth: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    let user: String
    var remaining: [NIOSSHPrivateKey]
    /// Every key was offered and refused.
    var rejected = false
    var onReject: (() -> Void)?

    init(user: String, keys: [NIOSSHPrivateKey]) {
        self.user = user
        self.remaining = keys
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard availableMethods.contains(.publicKey), !remaining.isEmpty else {
            rejected = true
            nextChallengePromise.succeed(nil)
            onReject?()
            return
        }
        let key = remaining.removeFirst()
        nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .privateKey(.init(privateKey: key))))
    }
}

/// Trust on first use, then refuse any other host key.
private final class PinnedHostKey: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let pinned: String?
    let seen: @Sendable (String) -> Void
    var mismatch: SSHError?

    init(pinned: String?, seen: @escaping @Sendable (String) -> Void) {
        self.pinned = pinned
        self.seen = seen
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let got = String(openSSHPublicKey: hostKey)
        if let pinned {
            if pinned == got {
                validationCompletePromise.succeed(())
            } else {
                mismatch = .hostKeyChanged(expected: pinned, got: got)
                validationCompletePromise.fail(mismatch!)
            }
        } else {
            seen(got)
            validationCompletePromise.succeed(())
        }
    }
}
