import Darwin
import Foundation
import HerdrKit

/// `kelpie-pair`'s command line.
///
///  - no subcommand: pair a phone (the code on screen, the typed confirmation, "Device paired");
///    `--text` shows the code as text, `--json` speaks `Sources/kelpie-pair/JSON.md` for the
///    desktop app, `--check` runs the pre-flight and prints what a code would carry;
///  - `list` and `revoke <fingerprint> [--yes]`: the phone keys pairing added (`KeyCommands`);
///  - `accept --id <id>`: the bootstrap key's forced command.
///
/// Subcommands are looked up in `subcommands`, so a new one is one entry there.
public enum PairCommand {
    public struct Options: Equatable, Sendable {
        public var port = 22
        public var addresses: [String] = []
        public var noFrom = false
        public var check = false
        public var text = false
        public var json = false
    }

    public typealias Subcommand = @Sendable (_ arguments: [String], _ environment: [String: String]) -> Int32

    /// `kelpie-pair <name> ...`: the arguments after the name.
    public static let subcommands: [String: Subcommand] = [
        "accept": { Accept.run(arguments: $0, environment: $1) },
        "list": { KeyCommands.run(["list"] + $0, environment: $1) },
        "revoke": { KeyCommands.run(["revoke"] + $0, environment: $1) },
    ]

    public static let usage = """
    usage: kelpie-pair [--text | --json] [--port N] [--address A]... [--no-from]
           kelpie-pair --check [--port N] [--address A]... [--no-from]
           kelpie-pair list                 (the phone keys in authorized_keys)
           kelpie-pair revoke <SHA256:fingerprint> [--yes]
           kelpie-pair accept --id <id>     (the bootstrap key's forced command)
    """

    public static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var args = arguments.makeIterator()
        while let arg = args.next() {
            switch arg {
            case "--check": options.check = true
            case "--no-from": options.noFrom = true
            case "--text": options.text = true
            case "--json": options.json = true
            case "--port":
                guard let value = args.next(), let port = Int(value), (1...65535).contains(port) else {
                    throw PairRefusal("--port needs a number from 1 to 65535")
                }
                options.port = port
            case "--address":
                guard let value = args.next() else { throw PairRefusal("--address needs a value") }
                options.addresses.append(value)
            case "-h", "--help":
                throw PairRefusal(usage)
            default:
                throw PairRefusal("Unknown argument \(arg.debugDescription)\n\(usage)")
            }
        }
        if options.text && options.json { throw PairRefusal("--text and --json don't go together\n\(usage)") }
        if options.check && (options.text || options.json) { throw PairRefusal("--check shows no code\n\(usage)") }
        return options
    }

    /// The whole program; returns the exit status.
    public static func main(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        if let name = arguments.first, let subcommand = subcommands[name] {
            return subcommand(Array(arguments.dropFirst()), environment)
        }
        let options: Options
        do {
            options = try parse(arguments)
        } catch {
            FileHandle.standardError.write(Data("kelpie-pair: \(error)\n".utf8))
            return 2
        }
        if options.check { return check(options, environment: environment) }
        return pair(options, environment: environment)
    }

    static func preflight(_ options: Options, environment: [String: String]) throws -> (Preflight.Report, String, [String]?) {
        let helper = try BootstrapLine.ownPath()
        var preflight = Preflight(paths: PairPaths.resolve(environment: environment))
        preflight.port = options.port
        preflight.environment = environment
        if !options.addresses.isEmpty { preflight.addressOverride = options.addresses }
        let report = try preflight.run()
        let from = options.noFrom ? nil : FromList.build(advertised: report.addresses, interfaces: NetInterface.current())
        return (report, helper, from)
    }

    static func check(_ options: Options, environment: [String: String]) -> Int32 {
        do {
            let (report, helper, from) = try preflight(options, environment: environment)
            var out = """
            name      \(machineName())
            user      \(report.user)
            shell     \(report.shell) (finds hc at \(report.hcPath))
            host key  \(report.hostKey.split(separator: " ")[0])
            addresses \(report.addresses.joined(separator: ", ")) port \(report.port)
            from=     \(from?.joined(separator: ",") ?? "(off)")
            command   \(helper) accept --id <id>

            """
            if !report.droppedForTailscaleSSH.isEmpty {
                out += "Left out (Tailscale SSH answers there): \(report.droppedForTailscaleSSH.joined(separator: ", "))\n"
            }
            FileHandle.standardOutput.write(Data(out.utf8))
            return 0
        } catch {
            FileHandle.standardError.write(Data("kelpie-pair: \(error)\n".utf8))
            return 1
        }
    }

    /// The pairing itself: pre-flight on the normal screen, then the session.
    static func pair(_ options: Options, environment: [String: String]) -> Int32 {
        let front: PairFront
        let terminal: RawTerminal?
        if options.json {
            front = JSONFront()
            terminal = nil
        } else {
            guard RawTerminal.isTerminal(0), RawTerminal.isTerminal(1) else {
                FileHandle.standardError.write(Data("kelpie-pair: needs a terminal to show the code; a program can use --json\n".utf8))
                return 2
            }
            let raw = RawTerminal()
            terminal = raw
            front = TerminalFront(terminal: raw, textMode: options.text, inHerdr: environment["HC_TERMINAL_ID"] != nil)
            FileHandle.standardError.write(Data("Checking this Mac...\n".utf8))
        }

        let settings: PairSession.Settings
        let dropped: [String]
        do {
            let (report, helper, from) = try preflight(options, environment: environment)
            var pairing = Pairing.Options(paths: PairPaths.resolve(environment: environment), helperPath: helper,
                                          user: report.user, hostKey: report.hostKey, from: from)
            pairing.now = { Int(Date().timeIntervalSince1970) }
            var s = PairSession.Settings(pairing: pairing, name: machineName(), addresses: report.addresses, port: report.port)
            dropped = report.droppedForTailscaleSSH
            if !dropped.isEmpty {
                s.notes.append("Left out, because Tailscale SSH answers there: \(dropped.joined(separator: ", ")).")
            }
            settings = s
        } catch {
            if let json = front as? JSONFront {
                json.emit(.error(reason: EndReason.preflight.rawValue, message: "\(error)", canRetry: false))
                json.emit(.finished(summary: nil))
            } else {
                FileHandle.standardError.write(Data("kelpie-pair: \(error)\n".utf8))
            }
            return 1
        }

        // Only now: SignalCleanup ignores the signals it catches, and the pre-flight's child
        // processes (the login shell's hc check) would inherit that.
        let live = LivePairing()
        let signals = SignalCleanup()
        signals.add { terminal?.restore() }
        signals.add { live.cleanup() }

        if let terminal {
            do {
                try terminal.enter()
            } catch {
                signals.uninstall()
                FileHandle.standardError.write(Data("kelpie-pair: \(error)\n".utf8))
                return 1
            }
        }
        let session = PairSession(settings: settings, front: front, selfTest: SelfTest(port: settings.port, probeLines: live.probeLines),
                                  live: live)
        let status = Blocking.run { await session.run() }
        signals.runCleanups()
        signals.uninstall()
        return status
    }

    /// The machine's name for the code (display only): the computer name, else the host name's
    /// first label, as long as `PairingName` accepts it.
    static func machineName() -> String {
        let candidates = [Host.current().localizedName,
                          ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init)]
        for case let name? in candidates {
            let trimmed = String(name.prefix(PairingName.maxLength)).trimmingCharacters(in: .whitespaces)
            if PairingName.isAcceptable(trimmed) { return trimmed }
        }
        return "this Mac"
    }
}

/// Runs async work to completion from synchronous code (the program's `main`).
enum Blocking {
    final class Box<T>: @unchecked Sendable { var value: T?; }

    static func run<T: Sendable>(_ body: @escaping @Sendable () async -> T) -> T {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await body()
            done.signal()
        }
        done.wait()
        return box.value!
    }
}
