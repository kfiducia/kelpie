import Foundation

/// What each Mac says back about its alerts to this phone (herdr-app `src/push/phones.rs`).
///
/// Each Mac's Herdr writes the document `herdr-app-push-status` on its own core:
/// `{"v": 1, "core": "studio", "phones": {"<device id>": {"ok_ms"?, "error"?, "error_ms"?, "off"?, "removed"?}}}`
/// - `ok_ms`: when an alert to this phone last went through.
/// - `error`: the last attempt's failure, when it failed: `refused` (the phone's token was
///   refused: expired, revoked or gone), `failed` (anything else), `no_route` (that Mac has no way
///   to send to it). Cleared by the next success.
/// - `off`: "Send alerts" is switched off for this phone in that Mac's Settings.
/// - `removed`: that Mac removed this phone from its alerts. It ignores this phone's record until
///   someone allows it again there, so the phone doesn't register there meanwhile
///   (`blocksRegistration`). Removing stops alerts only; the phone can still connect. Any client of
///   that core can write the document, so `removed` counts only while this phone's record is also
///   gone from that Mac's `herdr-mobile-devices` (removing deletes it): a forged `removed` alone
///   doesn't stop the phone registering (`effective`).
///
/// The machines menu stays quiet: a Mac whose alerts are fine shows nothing (`line` is nil).
public enum PushStatus {
    public static let document = "herdr-app-push-status"
    public static let version: Double = 1

    public enum Failure: String, Equatable, Sendable {
        case refused, failed
        case noRoute = "no_route"
    }

    /// One Mac's word on this phone.
    public struct Entry: Equatable, Sendable {
        public var okMs: UInt64?
        public var error: Failure?
        public var errorMs: UInt64?
        public var off: Bool
        public var removed: Bool

        public init(okMs: UInt64? = nil, error: Failure? = nil, errorMs: UInt64? = nil, off: Bool = false, removed: Bool = false) {
            self.okMs = okMs
            self.error = error
            self.errorMs = errorMs
            self.off = off
            self.removed = removed
        }
    }

    /// This phone's entry in a Mac's status document (`doc.get`'s `value`), under any of its device
    /// ids (current first). Nil when the Mac says nothing about it, or writes a version this build
    /// doesn't know. An unknown `error` kind reads as `failed`.
    public static func entry(in value: JSONValue?, ids: [String]) -> Entry? {
        guard let value, value["v"]?.number == version, case .object(let phones)? = value["phones"] else { return nil }
        guard let found = ids.lazy.compactMap({ phones[$0] }).first, case .object(let e) = found else { return nil }
        // Whole, in range, not negative: anything else (1e30, 1.5, -1) reads as missing, never traps.
        func ms(_ key: String) -> UInt64? { e[key]?.number.flatMap { UInt64(exactly: $0) } }
        func flag(_ key: String) -> Bool { if case .bool(true)? = e[key] { return true }; return false }
        return Entry(okMs: ms("ok_ms"), error: e["error"]?.string.map { Failure(rawValue: $0) ?? .failed },
                     errorMs: ms("error_ms"), off: flag("off"), removed: flag("removed"))
    }

    /// The machines-menu line for one Mac (its name as the menu shows it), or nil when nothing's wrong.
    public static func line(core: String, _ entry: Entry) -> String? {
        if entry.removed { return "\(core): this phone was removed from its alerts (allow it again in Herdr's Settings there)" }
        if entry.off { return "\(core): alerts off on this Mac" }
        switch entry.error {
        case .refused?: return "\(core): last alert failed (its alert pairing was refused; it renews when this phone reconnects)"
        case .failed?: return "\(core): last alert failed"
        case .noRoute?: return "\(core): can't send alerts to this phone yet"
        case nil: return nil
        }
    }

    /// Every Mac's line, by name, problems only.
    public static func lines(_ entries: [String: Entry], name: (String) -> String) -> [String] {
        entries.map { (name: name($0.key), entry: $0.value) }
            .sorted { $0.name < $1.name }
            .compactMap { line(core: $0.name, $0.entry) }
    }

    /// Whether this phone should leave its record off that Mac: it removed the phone. (That Mac
    /// ignores the record anyway; writing it would only churn the devices document.)
    public static func blocksRegistration(_ entry: Entry?) -> Bool { entry?.removed == true }

    /// `entry` as it counts: `removed` only while none of this phone's records (`ids`) is in that
    /// Mac's devices document (`doc.get`'s `value`).
    public static func effective(_ entry: Entry?, ids: [String], devices: JSONValue?) -> Entry? {
        guard var entry, entry.removed else { return entry }
        if ids.contains(where: { devices?[$0] != nil }) { entry.removed = false }
        return entry
    }

    /// Reads a Mac's status document (on `machine`, a Mac that core reaches; nil for its own), and
    /// its devices document when it says `removed`, and returns this phone's entry as it counts
    /// (`effective`). A Mac without the document (older Herdr) answers nil. Throws when a read
    /// fails: the caller keeps what it knew.
    public static func fetch(ids: [String], with client: some CoreCalling, on machine: String? = nil) async throws -> Entry? {
        var params: [String: JSONValue] = ["name": .string(document)]
        if let machine { params["on"] = .string(machine) }
        let found = entry(in: try await client.call("doc.get", params)["value"], ids: ids)
        guard found?.removed == true else { return found }
        params["name"] = .string(PushRegistration.document)
        return effective(found, ids: ids, devices: try await client.call("doc.get", params)["value"])
    }
}
