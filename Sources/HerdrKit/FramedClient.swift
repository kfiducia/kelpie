import Foundation

/// The kinds of frame on a framed `hc connect` connection (herdr-app src/hc.rs).
public enum FrameKind: UInt8, Sendable {
    case data = 0
    /// The receiver consumed this many bytes: the sender may send that many more.
    case credit = 1
    case close = 2
    /// cols (u16 LE), rows (u16 LE).
    case resize = 3
    case focus = 4
    /// The viewer's display facts (JSON).
    case facts = 5
    /// Bytes the terminal engine answered by itself (not typing).
    case automaticInput = 6
}

/// What arrives on a terminal's stream.
public enum StreamEvent: Sendable, Equatable {
    case data(Data)
    /// The core ended the stream; the payload says why (e.g. the program exited).
    case closed(JSONValue)
    /// The connection dropped. The program most likely still runs: reattach later.
    case lost
    /// The terminal's grid changed size (observers that asked for `resizeNotifications` only).
    /// A repaint at the new size follows: resize the screen before feeding it.
    case resized(cols: Int, rows: Int)
}

/// An attached terminal: its live bytes, and where to send keys and sizes.
public struct TerminalAttachment: Sendable {
    public let channel: UInt32
    public let terminal: Terminal
    /// Engine replies (cursor reports, colours) go as AUTOMATIC_INPUT, so the core
    /// doesn't take them for the person typing.
    public let automaticInput: Bool
    public let events: AsyncStream<StreamEvent>
}

/// One framed `hc connect` connection: JSON-RPC on channel 0, the event feed and
/// every attached terminal on channels of their own. One SSH session carries all of it.
///
/// Frames are `channel u32 LE | kind u8 | length u32 LE | payload`. The handshake is a
/// plain JSON line (`hello` with `framed: true`); everything after its reply is frames.
public actor FramedClient: CoreCalling {
    static let headerLength = 9
    /// What the subscriber lets the core send before it credits more (as herdr-app).
    static let feedWindow = 1 << 20

    private let transport: ByteTransport
    public private(set) var hello: Hello?
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var helloWaiter: CheckedContinuation<JSONValue, Error>?
    private var streams: [UInt32: AsyncStream<StreamEvent>.Continuation] = [:]
    /// Frames for a channel that arrived before its stream was registered.
    private var early: [UInt32: [StreamEvent]] = [:]
    private var automaticInputChannels: Set<UInt32> = []
    private var closed = false
    private var reader: Task<Void, Never>?
    private var answered: Set<Asked> = []
    /// Channels the phone let go of: late frames for them are dropped, not kept for later.
    private var detached: Set<UInt32> = []
    /// Every write goes through this one queue, in the order the actor made it:
    /// keystrokes, resizes and closes must reach the core in the order they happened.
    private let outbox: AsyncStream<Data>.Continuation
    private let writer: Task<Void, Never>

    public init(transport: ByteTransport) {
        self.transport = transport
        let (frames, outbox) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.outbox = outbox
        writer = Task {
            for await frame in frames {
                // A failed write means the connection is gone; the reader notices and fails everything.
                do { try await transport.write(frame) } catch { break }
            }
        }
    }

    // MARK: - Connecting

    /// Sends the framed hello and waits for its answer.
    @discardableResult
    public func start() async throws -> Hello {
        if let hello { return hello }
        let request: JSONValue = .object([
            "jsonrpc": .string("2.0"), "id": .number(0), "method": .string("hello"),
            "params": .object(["framed": .bool(true)]),
        ])
        let chunks = transport.chunks
        reader = Task { [weak self] in
            await self?.read(chunks)
        }
        let line = try JSONEncoder().encode(request) + Data([0x0A])
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            await self?.failHello(RPCError.timeout)
        }
        let reply = try await withCheckedThrowingContinuation { cont in
            helloWaiter = cont
            outbox.yield(line)
        }
        if let error = reply["error"], !error.isNull {
            throw RPCError.server(error)
        }
        let decoded = try (reply["result"] ?? .null).decode(Hello.self)
        hello = decoded
        return decoded
    }

    public func close() async {
        reader?.cancel()
        finish()
        writer.cancel()
        await transport.close()
    }

    // MARK: - Calls

    public func call(_ method: String, _ params: [String: JSONValue] = [:]) async throws -> JSONValue {
        try await call(method, params, timeout: .seconds(15))
    }

    /// A call that gives up after `timeout` (a big upload needs longer than a lookup).
    public func call(_ method: String, _ params: [String: JSONValue], timeout: Duration) async throws -> JSONValue {
        if closed { throw RPCError.closed }
        let id = nextID
        nextID += 1
        let request: JSONValue = .object([
            "jsonrpc": .string("2.0"), "id": .number(Double(id)),
            "method": .string(method), "params": .object(params),
        ])
        let payload = try JSONEncoder().encode(request)
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.fail(id, RPCError.timeout)
        }
        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            outbox.yield(Self.frame(0, .data, payload))
        }
    }

    // MARK: - Event feed

    /// The snapshot, then every notification, on a channel of this connection.
    /// Unlike plain mode, calls keep working on the same connection.
    public func subscribe(_ params: [String: JSONValue] = [:]) async throws -> (Snapshot, AsyncStream<CoreNotification>) {
        let result = try await call("events.subscribe", params)
        guard let channelNumber = result["channel"]?.number else { throw RPCError.server(code: 0, message: "events.subscribe returned no channel") }
        let channel = UInt32(channelNumber)
        let raw = register(channel)
        send(channel, .credit, Self.le32(UInt32(Self.feedWindow)))
        let snapshot = try result.decode(Snapshot.self)
        let (notes, sink) = AsyncStream<CoreNotification>.makeStream(bufferingPolicy: .unbounded)
        Task { [weak self] in
            var pending = Data()
            for await event in raw {
                guard case .data(let bytes) = event else { break }
                pending.append(bytes)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = Data(pending[pending.startIndex..<newline])
                    pending.removeSubrange(pending.startIndex...newline)
                    if let message = try? JSONDecoder().decode(JSONValue.self, from: line), let method = message["method"]?.string {
                        sink.yield(CoreNotification(method: method, params: message["params"] ?? .null))
                    }
                }
                await self?.credit(channel, bytes.count)
            }
            sink.finish()
        }
        return (snapshot, notes)
    }

    // MARK: - Terminals

    /// Opens a live stream to a terminal at the viewer's size. Credit each data
    /// chunk once it's drawn (`credit`), or the core stops sending.
    ///
    /// `observe`: watch only. The core drops what an observer types and never takes its size.
    /// `resizeNotifications` (observers): a `.resized` event before each repaint at a new size.
    /// `resumed`: this viewer takes the size only once it types or resizes, unless its size
    /// already is the terminal's.
    public func attach(terminal: String, cols: Int, rows: Int, history: Int = 2000, observe: Bool = false,
                       resizeNotifications: Bool = false, resumed: Bool = false) async throws -> TerminalAttachment {
        var params: [String: JSONValue] = [
            "terminal": .string(terminal), "cols": .number(Double(cols)), "rows": .number(Double(rows)),
            "history": .number(Double(history)),
        ]
        if observe { params["observe"] = .bool(true) }
        if observe && resizeNotifications { params["resize_notifications"] = .bool(true) }
        if resumed { params["resumed"] = .bool(true) }
        let result = try await call("terminal.attach", params)
        guard let channelNumber = result["channel"]?.number else { throw RPCError.server(code: 0, message: "terminal.attach returned no channel") }
        let channel = UInt32(channelNumber)
        let automatic = result["automatic_input"] == .bool(true) && (hello?.features.contains("automatic_input") ?? false)
        if automatic { automaticInputChannels.insert(channel) }
        let events = register(channel)
        let terminal = try (result["terminal"] ?? .null).decode(Terminal.self)
        return TerminalAttachment(channel: channel, terminal: terminal, automaticInput: automatic, events: events)
    }

    /// Keys the person typed.
    public func input(_ channel: UInt32, _ bytes: Data) {
        guard !bytes.isEmpty else { return }
        send(channel, .data, bytes)
    }

    /// Bytes the terminal engine answered by itself (e.g. a cursor position report).
    public func automaticInput(_ channel: UInt32, _ bytes: Data) {
        guard !bytes.isEmpty else { return }
        send(channel, automaticInputChannels.contains(channel) ? .automaticInput : .data, bytes)
    }

    public func resize(_ channel: UInt32, cols: Int, rows: Int) {
        send(channel, .resize, Self.le16(UInt16(clamping: cols)) + Self.le16(UInt16(clamping: rows)))
    }

    public func focus(_ channel: UInt32, _ focused: Bool) {
        send(channel, .focus, Data([focused ? 1 : 0]))
    }

    public func credit(_ channel: UInt32, _ bytes: Int) {
        guard bytes > 0 else { return }
        send(channel, .credit, Self.le32(UInt32(clamping: bytes)))
    }

    public func detach(_ channel: UInt32) {
        streams.removeValue(forKey: channel)?.finish()
        automaticInputChannels.remove(channel)
        early.removeValue(forKey: channel)
        detached.insert(channel)
        send(channel, .close, Data())
    }

    // MARK: - Answering (see Answer.swift)

    public func claim(_ asked: Asked) -> Bool {
        guard !answered.contains(where: { $0.overlaps(asked) }) else { return false }
        return answered.insert(asked).inserted
    }
    public func release(_ asked: Asked) { answered.remove(asked) }

    // MARK: - Reading

    private func read(_ chunks: AsyncThrowingStream<Data, Error>) async {
        var buffer = Data()
        var framed = false
        do {
            for try await chunk in chunks {
                buffer.append(chunk)
                if !framed {
                    guard let newline = buffer.firstIndex(of: 0x0A) else { continue }
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    framed = true
                    let reply = (try? JSONDecoder().decode(JSONValue.self, from: line)) ?? .null
                    helloWaiter?.resume(returning: reply)
                    helloWaiter = nil
                }
                while let (channel, kind, payload) = Self.takeFrame(&buffer) {
                    handle(channel, kind, payload)
                }
            }
        } catch {}
        finish()
    }

    /// Removes one whole frame from the front of `buffer`, if one is there.
    static func takeFrame(_ buffer: inout Data) -> (UInt32, UInt8, Data)? {
        guard buffer.count >= headerLength else { return nil }
        let start = buffer.startIndex
        let channel = readLE32(buffer, start)
        let kind = buffer[start + 4]
        let length = Int(readLE32(buffer, start + 5))
        guard buffer.count >= headerLength + length else { return nil }
        let payload = Data(buffer[(start + headerLength)..<(start + headerLength + length)])
        buffer.removeSubrange(start..<(start + headerLength + length))
        return (channel, kind, payload)
    }

    private func handle(_ channel: UInt32, _ kind: UInt8, _ payload: Data) {
        if channel == 0 {
            guard let message = try? JSONDecoder().decode(JSONValue.self, from: payload),
                  let id = message["id"]?.number, let cont = pending.removeValue(forKey: Int(id)) else { return }
            if let error = message["error"], !error.isNull {
                cont.resume(throwing: RPCError.server(error))
            } else {
                cont.resume(returning: message["result"] ?? .null)
            }
            return
        }
        let event: StreamEvent
        switch FrameKind(rawValue: kind) {
        case .data: event = .data(payload)
        case .close: event = .closed((try? JSONDecoder().decode(JSONValue.self, from: payload)) ?? .null)
        case .resize:
            guard let size = Self.size(payload) else { return }
            event = .resized(cols: size.cols, rows: size.rows)
        default: return
        }
        if let stream = streams[channel] {
            stream.yield(event)
        } else if !detached.contains(channel) {
            early[channel, default: []].append(event)
        }
        if case .closed = event {
            streams.removeValue(forKey: channel)?.finish()
            automaticInputChannels.remove(channel)
        }
    }

    private func register(_ channel: UInt32) -> AsyncStream<StreamEvent> {
        detached.remove(channel)
        let (stream, sink) = AsyncStream<StreamEvent>.makeStream(bufferingPolicy: .unbounded)
        let waiting = early.removeValue(forKey: channel) ?? []
        waiting.forEach { sink.yield($0) }
        if waiting.contains(where: { if case .closed = $0 { true } else { false } }) {
            sink.finish()
        } else {
            streams[channel] = sink
        }
        return stream
    }

    private func send(_ channel: UInt32, _ kind: FrameKind, _ payload: Data) {
        guard !closed else { return }
        outbox.yield(Self.frame(channel, kind, payload))
    }

    private func fail(_ id: Int, _ error: Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func failHello(_ error: Error) {
        helloWaiter?.resume(throwing: error)
        helloWaiter = nil
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        helloWaiter?.resume(throwing: RPCError.closed)
        helloWaiter = nil
        let waiting = pending
        pending = [:]
        waiting.values.forEach { $0.resume(throwing: RPCError.closed) }
        for stream in streams.values {
            stream.yield(.lost)
            stream.finish()
        }
        streams = [:]
        outbox.finish()
    }

    // MARK: - Encoding

    static func frame(_ channel: UInt32, _ kind: FrameKind, _ payload: Data) -> Data {
        le32(channel) + Data([kind.rawValue]) + le32(UInt32(payload.count)) + payload
    }

    static func le32(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xff), UInt8(value >> 8 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 24 & 0xff)])
    }

    static func le16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xff), UInt8(value >> 8)])
    }

    /// A RESIZE payload: cols (u16 LE), rows (u16 LE). Nil when short or zero.
    static func size(_ payload: Data) -> (cols: Int, rows: Int)? {
        guard payload.count >= 4 else { return nil }
        let s = payload.startIndex
        let cols = Int(payload[s]) | Int(payload[s + 1]) << 8
        let rows = Int(payload[s + 2]) | Int(payload[s + 3]) << 8
        return cols > 0 && rows > 0 ? (cols, rows) : nil
    }

    static func readLE32(_ data: Data, _ at: Data.Index) -> UInt32 {
        UInt32(data[at]) | UInt32(data[at + 1]) << 8 | UInt32(data[at + 2]) << 16 | UInt32(data[at + 3]) << 24
    }
}
