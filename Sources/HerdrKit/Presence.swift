import Foundation

/// The phone says which agent it's showing, so the Macs don't alert about what's already being
/// read (the "Presence" part of the contract shared with the desktop app).
///
/// The document `herdr-mobile-presence` lives on the core that **owns** the terminal:
/// `{"devices": {"<deviceID>": {"terminal": "t7", "name": "Kyle's iPhone", "until_ms": …}}}`.
/// The phone refreshes its entry every `refresh` while a terminal or chat screen is open and the
/// app is in front, each time `ttl` ahead, and removes it when it leaves (best effort; `ttl` covers
/// a removal that never lands). One terminal per device at a time.
public enum Presence {
    public static let document = "herdr-mobile-presence"
    public static let ttl: TimeInterval = 60
    public static let refresh: Duration = .seconds(20)

    /// Where an agent's presence goes: the machine that owns it (`on`, nil for the connected core
    /// itself) and its plain address there.
    public static func place(of address: String) -> (on: String?, terminal: String) {
        guard let slash = address.lastIndex(of: "/") else { return (nil, address) }
        return (String(address[..<slash]), String(address[address.index(after: slash)...]))
    }

    /// The document's value with this device's entry set (`entry`) or removed (nil), every other
    /// device and any field this phone doesn't know kept.
    public static func updated(_ value: JSONValue?, device: String, entry: (terminal: String, name: String, untilMs: UInt64)?) -> JSONValue {
        var top: [String: JSONValue] = [:]
        if case .object(let o)? = value { top = o }
        var devices: [String: JSONValue] = [:]
        if case .object(let d)? = top["devices"] { devices = d }
        if let entry {
            devices[device] = .object(["terminal": .string(entry.terminal), "name": .string(entry.name),
                                       "until_ms": .number(Double(entry.untilMs))])
        } else {
            devices[device] = nil
        }
        top["devices"] = .object(devices)
        return .object(top)
    }

    /// Sets or removes this device's entry, compare-and-set on the document's version, retried on
    /// a race. A removal when there's nothing to remove writes nothing.
    public static func write(device: String, entry: (name: String, untilMs: UInt64)?,
                             at address: String, with client: some CoreCalling) async throws {
        let (machine, terminal) = place(of: address)
        let entry = entry.map { (terminal: terminal, name: $0.name, untilMs: $0.untilMs) }
        for _ in 0..<3 {
            var params: [String: JSONValue] = ["name": .string(document)]
            if let machine { params["on"] = .string(machine) }
            let current = try await client.call("doc.get", params)
            if entry == nil, current["value"]?["devices"]?[device] == nil { return }
            params["value"] = updated(current["value"], device: device, entry: entry)
            params["version"] = .number(current["version"]?.number ?? 0)
            do {
                _ = try await client.call("doc.set", params)
                return
            } catch RPCError.server(_, _, "conflict") {
                continue // someone else wrote it in between: read again (any other error is thrown)
            }
        }
        throw RPCError.server(code: 0, message: "\(document) kept changing")
    }
}
