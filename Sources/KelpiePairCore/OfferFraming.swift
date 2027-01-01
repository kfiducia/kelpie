import Darwin
import Foundation
import HerdrKit

/// Where one message ends on the bootstrap session's stdin (and on the helper's socket): at the
/// `end` line of an offer, or after a first line of `PROBE` (the helper's own self-test). Never at
/// end of file: the session stays open for the reply. At most `PairingOffer.maxBytes`.
public enum OfferFraming {
    public static let probe = "PROBE"
    /// What `accept` sends the helper, in place of an offer it refused (the phone's bytes are
    /// never forwarded unless they parse), so the helper can say `invalid_offer`.
    public static let refusedOffer = "KELPIE-PAIR-REFUSED-OFFER"

    public enum Message: Equatable, Sendable {
        /// The bytes through the `end` line.
        case offer(Data)
        case probe
        /// `accept` refused the offer (`refusedOffer` as the first line).
        case refused
        case tooLarge
        /// No `end` yet.
        case incomplete
    }

    public static func scan(_ buffer: Data) -> Message {
        var start = buffer.startIndex
        var first = true
        for index in buffer.indices where buffer[index] == 0x0A {
            var line = buffer[start..<index]
            if line.last == 0x0D { line = line.dropLast() }
            let consumed = buffer.distance(from: buffer.startIndex, to: index) + 1
            guard consumed <= PairingOffer.maxBytes else { return .tooLarge }
            if first && line.elementsEqual(probe.utf8) { return .probe }
            if first && line.elementsEqual(refusedOffer.utf8) { return .refused }
            if line.elementsEqual("end".utf8) { return .offer(Data(buffer[buffer.startIndex...index])) }
            first = false
            start = buffer.index(after: index)
        }
        return buffer.count >= PairingOffer.maxBytes ? .tooLarge : .incomplete
    }

    public enum ReadResult: Equatable, Sendable {
        case message(Message)
        case timedOut
        /// End of file (or an error) before a whole message.
        case closed
    }

    /// Reads `fd` until `scan` finds a whole message, waiting at most `timeout` in all.
    public static func read(_ fd: Int32, timeout: TimeInterval) -> ReadResult {
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return .timedOut }
            guard Posix.waitReadable(fd, milliseconds: Int32(min(left, 1) * 1000) + 1) else { continue }
            guard let chunk = Posix.read(fd, max: PairingOffer.maxBytes + 1 - buffer.count), !chunk.isEmpty else {
                return .closed
            }
            buffer.append(chunk)
            let message = scan(buffer)
            if message != .incomplete { return .message(message) }
        }
    }
}
