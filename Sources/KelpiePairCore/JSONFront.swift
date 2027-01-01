import Darwin
import Foundation
import HerdrKit

/// `kelpie-pair --json`: the protocol the desktop app speaks to draw the QR itself. One JSON
/// object per line each way; `Sources/kelpie-pair/JSON.md` is the contract.
public enum PairJSON {
    /// What the helper writes on stdout.
    public enum Event: Equatable, Sendable {
        case selftest(keyType: String, login: String)
        case code(code: String, exp: Int, name: String, addrs: [String], port: Int, user: String, notes: [String])
        case offer(phone: String?, keys: [String], attempt: Int, tries: Int)
        case busy(message: String)
        case paired(phone: String?, fingerprints: [String], keys: [String], alreadyPresent: Int)
        case revoked(fingerprints: [String], problem: String?)
        case error(reason: String, message: String, canRetry: Bool)
        case rejected(message: String)
        case finished(summary: String?)
    }

    /// The longest command line read; anything longer is rejected.
    public static let maxCommandBytes = 4096

    public static func encode(_ event: Event) -> String {
        var object: [String: Any]
        switch event {
        case .selftest(let keyType, let login):
            object = ["event": "selftest", "kt": keyType, "login": login]
        case .code(let code, let exp, let name, let addrs, let port, let user, let notes):
            object = ["event": "code", "code": code, "exp": exp, "name": name, "addrs": addrs, "port": port,
                      "user": user, "notes": notes]
        case .offer(let phone, let keys, let attempt, let tries):
            object = ["event": "offer", "phone": phone ?? NSNull(), "keys": keys, "attempt": attempt, "tries": tries]
        case .busy(let message):
            object = ["event": "busy", "message": message]
        case .paired(let phone, let fingerprints, let keys, let alreadyPresent):
            object = ["event": "paired", "phone": phone ?? NSNull(), "fingerprints": fingerprints, "keys": keys,
                      "alreadyPresent": alreadyPresent]
        case .revoked(let fingerprints, let problem):
            object = ["event": "revoked", "fingerprints": fingerprints, "problem": problem ?? NSNull()]
        case .error(let reason, let message, let canRetry):
            object = ["event": "error", "reason": reason, "message": message, "canRetry": canRetry]
        case .rejected(let message):
            object = ["event": "rejected", "message": message]
        case .finished(let summary):
            object = ["event": "finished", "summary": summary ?? NSNull()]
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    public enum CommandError: Error, Equatable, Sendable, CustomStringConvertible {
        case notJSON, tooLong, unknown(String), missingCode
        public var description: String {
            switch self {
            case .notJSON: "not a JSON object with a \"cmd\" string"
            case .tooLong: "longer than \(PairJSON.maxCommandBytes) bytes"
            case .unknown(let cmd): "unknown cmd \(cmd.debugDescription)"
            case .missingCode: "confirm needs a \"code\" string (empty declines)"
            }
        }
    }

    /// One line from stdin.
    public static func decode(command line: String) throws -> FrontCommand {
        guard line.utf8.count <= maxCommandBytes else { throw CommandError.tooLong }
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let cmd = object["cmd"] as? String else { throw CommandError.notJSON }
        switch cmd {
        case "confirm":
            guard let code = object["code"] as? String, code.count <= 64 else { throw CommandError.missingCode }
            return .confirm(code)
        case "fresh": return .fresh
        case "revoke": return .revoke
        case "done": return .done
        case "cancel": return .cancel
        default: throw CommandError.unknown(cmd)
        }
    }
}

/// The `--json` front end: no TTY, events on `output`, commands from `input`. End of input
/// cancels (and cleans up), as closing the app's window does.
public final class JSONFront: PairFront, @unchecked Sendable {
    let input: Int32
    let output: Int32
    private let lock = NSLock()

    public init(input: Int32 = 0, output: Int32 = 1) {
        self.input = input
        self.output = output
    }

    public func emit(_ event: PairJSON.Event) {
        let line = Data((PairJSON.encode(event) + "\n").utf8)
        lock.withLock { _ = try? Posix.write(output, line) }
    }

    public func start(_ send: @escaping @Sendable (FrontCommand) -> Void) {
        let input = self.input
        let thread = Thread { [weak self] in
            var buffer = Data()
            var discarding = false
            while true {
                guard let chunk = Posix.read(input), !chunk.isEmpty else { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    if discarding {
                        discarding = false
                        continue
                    }
                    let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    do {
                        send(try PairJSON.decode(command: text))
                    } catch {
                        self?.emit(.rejected(message: "\(error)"))
                    }
                }
                if buffer.count > PairJSON.maxCommandBytes {
                    buffer = Data()
                    discarding = true
                    self?.emit(.rejected(message: "\(PairJSON.CommandError.tooLong)"))
                }
            }
            send(.cancel)
        }
        thread.start()
    }

    public func selfTested(_ report: SelfTestReport) {
        emit(.selftest(keyType: report.keyType, login: report.loginKey))
    }

    public func showCode(_ screen: CodeScreen) {
        emit(.code(code: screen.encoded, exp: screen.code.expires, name: screen.code.name, addrs: screen.code.addresses,
                   port: screen.code.port, user: screen.code.user, notes: screen.notes))
    }

    public func tick(secondsLeft: Int) {}

    public func ask(_ offer: PairingOffer, attempt: Int, tries: Int) {
        emit(.offer(phone: offer.name, keys: offer.keyDescriptions, attempt: attempt, tries: tries))
    }

    public func busy(_ message: String) { emit(.busy(message: message)) }

    public func rejected(_ message: String) { emit(.rejected(message: message)) }

    public func paired(_ screen: PairedScreen) {
        emit(.paired(phone: screen.phone, fingerprints: screen.fingerprints, keys: screen.keyTypes,
                     alreadyPresent: screen.alreadyPresent))
    }

    public func revoked(fingerprints: [String], problem: String?) {
        emit(.revoked(fingerprints: fingerprints, problem: problem))
    }

    public func ended(_ reason: EndReason, message: String, canRetry: Bool) {
        emit(.error(reason: reason.rawValue, message: message, canRetry: canRetry))
    }

    public func finish(summary: String?) { emit(.finished(summary: summary)) }
}
