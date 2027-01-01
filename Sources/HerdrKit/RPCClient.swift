import Foundation

/// A byte pipe to `hc connect` that carries one JSON message per line:
/// a local process on the Mac (tests, development) or an SSH exec channel on the phone.
public protocol LineTransport: Sendable {
    /// Writes one message; the transport adds the newline.
    func send(_ line: Data) async throws
    /// Every line the core writes, in order. Ends when the connection closes.
    var lines: AsyncThrowingStream<Data, Error> { get }
    func close() async
}

public enum RPCError: Error, Equatable, Sendable {
    /// The core answered with a JSON-RPC error. `kind` is the core's own word for it
    /// (`data.kind`: not_found, unavailable, …) when it gave one; the message is for people.
    case server(code: Int, message: String, kind: String? = nil)
    /// The connection closed before the answer came.
    case closed
    /// The connection now carries only events (plain mode after `events.subscribe`).
    case subscribed
    /// No answer in time.
    case timeout

    /// The error in a JSON-RPC reply's `error` member.
    static func server(_ error: JSONValue) -> RPCError {
        .server(code: Int(error["code"]?.number ?? 0), message: error["message"]?.string ?? "",
                kind: error["data"]?["kind"]?.string)
    }
}

/// In words, for any place that shows one as it is (not "RPCError error 1").
extension RPCError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .server(_, let message, let kind):
            return message.isEmpty ? (kind == "not_found" ? "Not found on the machine." : "The machine refused the request.") : message
        case .closed: return "The connection to the machine closed."
        case .subscribed: return "The connection is busy."
        case .timeout: return "The machine didn't answer in time."
        }
    }
}

/// A JSON-RPC notification from the core (`event`, `heartbeat`, `missed`).
public struct CoreNotification: Sendable, Equatable {
    public var method: String
    public var params: JSONValue
}

/// JSON-RPC over one `hc connect` connection, in plain (unframed) mode.
///
/// Plain mode has one rule a caller must know: once `events.subscribe` is sent,
/// the connection carries only notifications. So a phone keeps two connections
/// per machine — one for calls, one for the event feed — and `subscribe()`
/// hands this client over to being a feed.
public actor RPCClient: CoreCalling {
    private let transport: LineTransport
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var subscribed = false
    private var closed = false
    private var reader: Task<Void, Never>?
    /// Dialogs being answered or already answered (see `answer(_:to:)`).
    private var answered: Set<Asked> = []
    private let notificationStream: AsyncStream<CoreNotification>
    private let notificationSink: AsyncStream<CoreNotification>.Continuation

    public init(transport: LineTransport) {
        self.transport = transport
        (notificationStream, notificationSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(10_000))
    }

    /// Starts reading the core's replies. The first call does it too.
    public func start() {
        guard reader == nil else { return }
        let lines = transport.lines
        reader = Task { [weak self] in
            do {
                for try await line in lines {
                    await self?.handle(line)
                }
            } catch {}
            await self?.finish()
        }
    }

    /// Calls a method and returns its `result`.
    public func call(_ method: String, _ params: [String: JSONValue] = [:]) async throws -> JSONValue {
        if closed { throw RPCError.closed }
        if subscribed { throw RPCError.subscribed }
        start()
        let id = nextID
        nextID += 1
        let request: JSONValue = .object([
            "jsonrpc": .string("2.0"), "id": .number(Double(id)),
            "method": .string(method), "params": .object(params),
        ])
        let data = try JSONEncoder().encode(request)
        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            Task {
                do { try await transport.send(data) } catch { self.fail(id, error) }
            }
        }
    }

    public func call<T: Decodable>(_ method: String, _ params: [String: JSONValue] = [:], as type: T.Type) async throws -> T {
        try await call(method, params).decode(T.self)
    }

    public func hello() async throws -> Hello {
        try await call("hello", [:], as: Hello.self)
    }

    /// Turns this connection into an event feed: the snapshot now, then every
    /// notification. No further calls are possible on it.
    public func subscribe(_ params: [String: JSONValue] = [:]) async throws -> (Snapshot, AsyncStream<CoreNotification>) {
        let result = try await call("events.subscribe", params)
        // The core answered, so this connection now carries only events, even
        // if the snapshot below fails to decode.
        subscribed = true
        return (try result.decode(Snapshot.self), notificationStream)
    }

    public func close() async {
        reader?.cancel()
        await transport.close()
        finish()
    }

    /// Marks a dialog as being answered; false if it already is or was.
    public func claim(_ asked: Asked) -> Bool {
        guard !answered.contains(where: { $0.overlaps(asked) }) else { return false }
        return answered.insert(asked).inserted
    }

    /// Lets a dialog be answered again: nothing reached the program.
    public func release(_ asked: Asked) { answered.remove(asked) }

    // MARK: - Reading

    private func handle(_ line: Data) {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: line) else { return }
        if let method = message["method"]?.string {
            notificationSink.yield(CoreNotification(method: method, params: message["params"] ?? .null))
            return
        }
        guard let idNumber = message["id"]?.number, let cont = pending.removeValue(forKey: Int(idNumber)) else { return }
        if let error = message["error"], !error.isNull {
            cont.resume(throwing: RPCError.server(error))
        } else {
            cont.resume(returning: message["result"] ?? .null)
        }
    }

    private func fail(_ id: Int, _ error: Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        let waiting = pending
        pending = [:]
        waiting.values.forEach { $0.resume(throwing: RPCError.closed) }
        notificationSink.finish()
    }
}
