import Foundation

/// Each Mac's alert pairing (its own relay send token, `RelayState.MachineToken`) expires 90 days
/// after this phone last reached that Mac. The relay enforces it (CONTRACT.md "Labelled token
/// expiry"), so it holds even if the phone is lost or never opened again. Only the phone renews:
/// after it reached a Mac (connected and got its `hello`, or wrote its record through a hub), it
/// sends `renew_tokens`, at most about once a day per Mac. A Mac's own pushes never renew it.
///
/// About 7 days before, the machines menu warns; after it, the menu says alerts are paused, and the
/// next renewal (answered `false`) leads to a fresh token through the usual `issue_tokens` path.
/// The pure parts live here; the app's `RelayRegistration` sends the requests.
public enum PairingExpiry {
    static let dayMs: UInt64 = 24 * 3600 * 1000
    /// The relay stops a Mac's token this long after its last renewal (its `TOKEN_IDLE_MS`).
    public static let lifetimeMs: UInt64 = 90 * dayMs
    /// A Mac reached again sooner than this after its last renewal isn't renewed again (the
    /// relay's `TOKEN_RENEW_MIN_MS`: it ignores a sooner renewal anyway).
    public static let renewAfterMs: UInt64 = 20 * 3600 * 1000
    /// The machines menu warns this long before a token expires.
    public static let warnBeforeMs: UInt64 = 7 * dayMs

    /// The reached Macs whose token to renew now, sorted: those holding a token of their own (not
    /// being revoked) that is due (`renewDue`).
    public static func toRenew(reached: Set<String>, tokens: [String: RelayState.MachineToken], excluding: Set<String> = [],
                               nowMs: UInt64) -> [String] {
        reached.subtracting(excluding).filter { key in tokens[key].map { renewDue($0, nowMs: nowMs) } ?? false }.sorted()
    }

    /// Whether a token is due a renewal: about once a day. Measured against the relay's expiry
    /// where known (more than 20 hours of its 90 days used), so a phone clock that was wrong when it
    /// last renewed can't hold renewals back. Without it, from the last renewal on this phone's clock;
    /// a renewal time in the future (the clock was ahead, then corrected) counts as due, never as
    /// "just renewed". Unknown (stored before expiry existed): due.
    public static func renewDue(_ token: RelayState.MachineToken, nowMs: UInt64) -> Bool {
        if let expires = token.expiresMs {
            return expires <= nowMs || expires - nowMs < lifetimeMs - renewAfterMs
        }
        guard let last = token.renewedMs else { return true }
        return nowMs < last || nowMs - last >= renewAfterMs
    }

    /// A token's times once the relay confirmed it (issued or renewed): its expiry as the relay said
    /// (90 days from now if it said nothing), and the renewal it implies, so the two never drift.
    public static func confirmed(expiresMs: UInt64?, nowMs: UInt64) -> (renewedMs: UInt64, expiresMs: UInt64) {
        guard let expires = expiresMs, expires >= lifetimeMs else { return (nowMs, nowMs + lifetimeMs) }
        return (expires - lifetimeMs, expires)
    }

    /// `state` after the relay answered a `renew_tokens` for `labels` (`MacKey` → label). A live
    /// token gets its new times; one the relay no longer has (expired, or unknown to it) is dropped,
    /// and its Mac is returned to be issued a fresh token. A label the answer doesn't mention (an
    /// odd answer) is left as it was.
    public static func applyRenewal(_ state: RelayState, labels: [String: String], answer: PushRelay.Updated,
                                    nowMs: UInt64) -> (state: RelayState, reissue: [String]) {
        var state = state
        var reissue: [String] = []
        for (machine, label) in labels.sorted(by: { $0.key < $1.key }) {
            // Only if the Mac still holds that same token (nothing re-issued it meanwhile).
            guard var token = state.machineTokens?[machine], token.label == label, let live = answer.renewed?[label] else { continue }
            if live {
                (token.renewedMs, token.expiresMs) = confirmed(expiresMs: answer.expiresMs?[label], nowMs: nowMs)
                state.machineTokens?[machine] = token
            } else {
                state.machineTokens?[machine] = nil
                reissue.append(machine)
            }
        }
        return (state, reissue)
    }

    /// When a token expires: the relay's word where it gave one, else 90 days from its last renewal;
    /// nil when neither is known (stored before expiry existed: the relay gave it 90 days from its
    /// deploy, and the next renewal tells).
    public static func expiry(of token: RelayState.MachineToken) -> UInt64? {
        token.expiresMs ?? token.renewedMs.map { $0 + lifetimeMs }
    }

    public enum Standing: Equatable, Sendable {
        case fine
        /// Expires within a week: whole days left, rounded up (1 on its last day).
        case expiring(daysLeft: Int)
        case expired
    }

    public static func standing(expiresMs: UInt64, nowMs: UInt64) -> Standing {
        guard nowMs < expiresMs else { return .expired }
        let left = expiresMs - nowMs
        guard left <= warnBeforeMs else { return .fine }
        return .expiring(daysLeft: Int((left + dayMs - 1) / dayMs))
    }

    /// The machines menu's line for one Mac, or nil while it's fine. Never a token or label.
    public static func line(name: String, _ standing: Standing) -> String? {
        switch standing {
        case .fine: nil
        case .expiring(let days):
            "Alerts from \(name) stop in \(days) \(days == 1 ? "day" : "days") unless this phone connects to it"
        case .expired:
            "Alerts from \(name) are paused: they resume once this phone connects to it again"
        }
    }

    /// The menu's lines for every Mac by `MacKey` → expiry, named by `name`, sorted by name. Removed
    /// Macs (`excluding`) have their own lines.
    public static func lines(expiry: [String: UInt64], excluding: Set<String> = [], nowMs: UInt64,
                             name: (String) -> String) -> [String] {
        expiry.filter { !excluding.contains($0.key) }
            .map { (name: name($0.key), standing: standing(expiresMs: $0.value, nowMs: nowMs)) }
            .sorted { $0.name < $1.name }
            .compactMap { line(name: $0.name, $0.standing) }
    }
}
