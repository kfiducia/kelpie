import Foundation

/// A connection that can call herdr-core methods: plain (`RPCClient`) or framed (`FramedClient`).
/// `answer(_:to:)` and `keys(_:terminal:)` in Answer.swift work over either.
public protocol CoreCalling: Actor {
    func call(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue
    /// Marks a dialog as being answered; false if it already is or was.
    func claim(_ asked: Asked) -> Bool
    /// Lets a dialog be answered again: nothing reached the program.
    func release(_ asked: Asked)
}

extension CoreCalling {
    public func callDecoding<T: Decodable>(_ method: String, _ params: [String: JSONValue] = [:], as type: T.Type) async throws -> T {
        try await call(method, params).decode(T.self)
    }
}
