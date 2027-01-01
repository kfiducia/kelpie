import Darwin
import Foundation
import HerdrKit

/// `kelpie-pair accept --id <id>`: the forced command on the bootstrap line, so the only code a
/// holder of the seed can reach. It never opens `authorized_keys` or any other file: it connects
/// to the helper's socket, passes one checked message along, relays the answers, and exits.
///
///  1. The id must be 22 base64url characters and its socket must exist, else
///     `KELPIE-PAIR-ERR unknown_pairing`.
///  2. It connects first: that is what makes the helper remove the bootstrap line.
///  3. It reads stdin up to the `end` line (or a first line of `PROBE`), never waiting for end of
///     file since the session stays open for the reply: at most 8 KiB, at most 15 s. An offer must
///     pass `PairingOffer.parse`; it is forwarded in its canonical form.
///  4. It relays the helper's answers to stdout until the helper closes, or the phone hangs up.
public enum Accept {
    public static let readTimeout: TimeInterval = 15

    /// Returns the exit status. `arguments` are the ones after `accept`.
    public static func run(arguments: [String], environment: [String: String], input: Int32 = 0, output: Int32 = 1,
                           readTimeout: TimeInterval = Accept.readTimeout) -> Int32 {
        func say(_ reply: PairingReply) { try? Posix.write(output, Data(reply.line.utf8)) }
        /// The phone hears `invalid_key`; the helper hears that an offer was refused (not the
        /// offer itself), so it ends `invalid_offer` rather than `phone_left`.
        func refuse(_ fd: Int32) {
            try? Posix.write(fd, Data((OfferFraming.refusedOffer + "\n").utf8))
            say(.err(.invalidKey))
        }

        guard arguments.count == 2, arguments[0] == "--id", PairingCode.isID(arguments[1]) else {
            say(.err(.unknownPairing))
            return 2
        }
        let path = PairPaths.resolve(environment: environment).socket(id: arguments[1])
        guard let st = Posix.lstat(path), Posix.isSocket(st), st.st_uid == getuid(),
              let fd = try? UnixSocket.connect(to: path) else {
            say(.err(.unknownPairing))
            return 1
        }
        defer { close(fd) }
        guard UnixSocket.peerUID(fd) == getuid() else {
            say(.err(.unknownPairing))
            return 1
        }

        switch OfferFraming.read(input, timeout: readTimeout) {
        case .message(.probe):
            try? Posix.write(fd, Data((OfferFraming.probe + "\n").utf8))
        case .message(.offer(let data)):
            guard let offer = try? PairingOffer.parse(data) else {
                refuse(fd)
                return 1
            }
            try? Posix.write(fd, Data(offer.text.utf8))
        case .message(.tooLarge), .message(.refused):
            refuse(fd)
            return 1
        case .message(.incomplete), .timedOut:
            say(.err(.timeout))
            return 1
        case .closed:
            return 1
        }
        relay(from: fd, to: output, watching: input)
        return 0
    }

    /// Copies the helper's answers to stdout until it closes, or stdin ends (the phone left).
    /// Anything more on stdin is read and dropped, never forwarded.
    static func relay(from socket: Int32, to output: Int32, watching input: Int32) {
        var fds = [pollfd(fd: socket, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: input, events: Int16(POLLIN), revents: 0)]
        while true {
            let n = poll(&fds, nfds_t(fds.count), -1)
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if fds[0].revents != 0 {
                guard let data = Posix.read(socket), !data.isEmpty else { return }
                guard (try? Posix.write(output, data)) != nil else { return }
            }
            if fds[1].revents != 0 {
                // More from the phone after its message is read and dropped, never forwarded.
                guard let data = Posix.read(input), !data.isEmpty else {
                    // The phone hung up: tell the helper by closing.
                    shutdown(socket, SHUT_RDWR)
                    return
                }
            }
        }
    }
}
