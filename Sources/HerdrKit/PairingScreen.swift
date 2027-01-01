import Foundation

/// The words and decisions of the phone's pairing screens, kept out of the views so they're
/// tested here. The flow itself is `PairingClient`; what to do with the machines already on the
/// phone is `PairingPlan`.
public enum PairingScreen {
    /// What the scanner reacts to: only strings that start `KELPIE-PAIR:`, so a stray QR does
    /// nothing.
    public static func isCandidate(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(PairingCode.prefix)
    }

    /// Said for any text that doesn't decode (or a code for the demo's machines).
    public static let notACode = "This isn't a Kelpie pairing code."

    /// The decoded code, or the message to show. An expired code (by more than the allowed skew)
    /// is refused here, before anything connects.
    public static func read(_ text: String, now: Int) -> Result<PairingCode, Refusal> {
        guard let code = try? PairingCode.decode(text) else { return .failure(.notACode) }
        guard !code.isExpired(now: now) else {
            code.seed.wipe()
            return .failure(.expired)
        }
        return .success(code)
    }

    public enum Refusal: Error, Equatable, Sendable {
        case notACode, expired

        public var message: String {
            switch self {
            case .notACode: PairingScreen.notACode
            case .expired: PairingFailure.expired.message(name: "")
            }
        }
    }

    /// "Add studio (person@192.0.2.10)? The code expires in 1:32."
    public static func question(_ code: PairingCode, now: Int) -> String {
        "Add \(code.name) (\(code.user)@\(code.addresses[0]))? The code expires in \(countdown(code.secondsLeft(now: now)))."
    }

    /// What pairing gives the machine, said plainly before Pair.
    public static func gives(_ code: PairingCode) -> String {
        "\(code.name) will get this phone's alerts and can show you its agents."
    }

    /// "1:32"; "0:00" once it's run out.
    public static func countdown(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }

    /// "Type 482 913 on the machine."
    public static func typeThis(_ sas: UInt32) -> String {
        "Type \(PairingSAS.display(sas)) on the machine."
    }

    /// What `PairingPlan` means for the screen.
    public enum PlanStep: Equatable, Sendable {
        /// Go ahead; `host` is what to store.
        case proceed(host: String)
        /// Stop, with this message: remove and re-add (no re-pin until that's decided).
        case refuse(String)
        /// Ask first: replace `hosts` (they're removed once pairing succeeds) or cancel.
        case askReplace(hosts: [String], message: String)
    }

    public static func step(_ plan: PairingPlan, name: String) -> PlanStep {
        switch plan {
        case .add(let host), .reEnroll(let host):
            return .proceed(host: host)
        case .refuseDifferentKey(let host, _):
            return .refuse("\(name) is already on this phone as \(host), pinned to a different host key than the code shows. "
                           + "If its key really changed, remove \(host) from the machines menu, then pair again.")
        case .warnDuplicate(let hosts):
            let list = hosts.joined(separator: ", ")
            return .askReplace(hosts: hosts,
                               message: "\(name) looks like a machine already on this phone as \(list). Replace "
                                   + (hosts.count == 1 ? "that entry" : "those entries") + " with the paired one, or cancel?")
        }
    }

    /// The first real login after `OK`, which decides whether to say "Paired".
    public enum FirstLogin: Equatable, Sendable {
        case connected
        /// sshd refused the phone's real key.
        case notAuthorized
        /// The key itself wouldn't open (or Face ID was declined): the existing key messages say why.
        case keyProblem(String?)
        /// Didn't connect for another reason, with its words.
        case failed(String)
        /// Nothing settled in time.
        case timedOut

        public func message(name: String) -> String {
            switch self {
            case .connected: "Paired with \(name)."
            case .notAuthorized:
                "\(name) added this phone's key, but its SSH server refused it. Check PubkeyAcceptedAlgorithms."
            case .keyProblem(let words):
                words ?? "\(name) added this phone's key, but Face ID didn't unlock it. Tap Locked to connect."
            case .failed(let why):
                "\(name) added this phone's key, but the first connection failed: \(why)"
            case .timedOut:
                "\(name) added this phone's key, but the first connection didn't finish in time. It keeps trying from the list."
            }
        }
    }

    /// The command lines the scanner screen offers to copy (the source build; the desktop app has
    /// its own "Pair a phone..." window).
    public static let helperCommands = "swift build -c release --product kelpie-pair\n.build/release/kelpie-pair"
}

extension PairingCode {
    /// Wipes the seed now (a cancelled or finished pairing): the code can't log in from this phone
    /// afterwards. Copies of the code share the seed, so they lose it too.
    public func discardSeed() { seed.wipe() }
}
