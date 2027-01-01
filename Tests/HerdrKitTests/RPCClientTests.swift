import Foundation
import Testing
@testable import HerdrKit

/// A core that answers from a script: each request method maps to a result.
final class FakeCore: LineTransport, @unchecked Sendable {
    let lines: AsyncThrowingStream<Data, Error>
    private let sink: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var _sent: [JSONValue] = []
    var answers: [String: JSONValue]
    var errors: [String: (Int, String)] = [:]
    /// The core's `data.kind` for an error in `errors`.
    var errorKinds: [String: String] = [:]
    /// Never answers: the line goes out and nothing comes back.
    var silent = false
    /// What a method's answer makes of the others: the first time it is called, these replace `answers`.
    var after: [String: [String: JSONValue]] = [:]
    /// The same, applied on the first call made once `after` has been used up.
    var later: [String: [String: JSONValue]] = [:]

    init(answers: [String: JSONValue] = [:]) {
        self.answers = answers
        (lines, sink) = AsyncThrowingStream.makeStream()
    }

    var sent: [JSONValue] { lock.withLock { _sent } }

    func send(_ line: Data) async throws {
        let request = try JSONDecoder().decode(JSONValue.self, from: line)
        lock.withLock { _sent.append(request) }
        if silent { return }
        let method = request["method"]!.string!
        let id = request["id"]!
        let reply: JSONValue = if let (code, message) = errors[method] {
            .object(["jsonrpc": .string("2.0"), "id": id, "error": .object([
                "code": .number(Double(code)), "message": .string(message),
                "data": errorKinds[method].map { .object(["kind": .string($0)]) } ?? .null,
            ])])
        } else {
            .object(["jsonrpc": .string("2.0"), "id": id, "result": answers[method] ?? .null])
        }
        // `later` waits for a read made after the key, so it never lands on the check before it.
        if after.isEmpty, sent.contains(where: { $0["method"]?.string == "terminal.keys" }) {
            for (name, value) in later.removeValue(forKey: method) ?? [:] { answers[name] = value }
        }
        for (name, value) in after.removeValue(forKey: method) ?? [:] { answers[name] = value }
        sink.yield(try JSONEncoder().encode(reply))
    }

    func push(_ notification: JSONValue) throws { sink.yield(try JSONEncoder().encode(notification)) }
    func close() async { sink.finish() }
}

func json(_ text: String) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

@Suite struct RPCClientTests {
    @Test func callsGetTheirOwnAnswers() async throws {
        let core = FakeCore(answers: [
            "hello": try json(#"{"core":{"id":"abc","name":"studio"},"generation":1,"features":["events"],"methods":["hello"],"framed":false}"#),
            "server.status": try json(#"{"version":"0.1.23"}"#),
        ])
        let client = RPCClient(transport: core)
        // No start(): the first call starts reading.
        async let hello = client.hello()
        async let status = client.call("server.status")
        #expect(try await hello.core.name == "studio")
        #expect(try await status["version"]?.string == "0.1.23")
    }

    @Test func serverErrorsAreThrown() async throws {
        let core = FakeCore()
        core.errors["terminal.get"] = (-32602, "no terminal t99")
        let client = RPCClient(transport: core)
        await client.start()
        await #expect(throws: RPCError.server(code: -32602, message: "no terminal t99")) {
            try await client.call("terminal.get", ["terminal": .string("t99")])
        }
    }

    @Test func aSubscribedConnectionOnlyCarriesEvents() async throws {
        let core = FakeCore(answers: ["events.subscribe": try json(#"{"seq":5,"terminals":[]}"#)])
        let client = RPCClient(transport: core)
        await client.start()
        let (snapshot, notes) = try await client.subscribe()
        #expect(snapshot.seq == 5)
        await #expect(throws: RPCError.subscribed) { try await client.call("hello") }

        try core.push(try json(#"{"jsonrpc":"2.0","method":"heartbeat","params":{"seq":5}}"#))
        await core.close()
        var got: [String] = []
        for await note in notes { got.append(note.method) }
        #expect(got == ["heartbeat"])
    }

    @Test func pendingCallsFailWhenTheConnectionCloses() async throws {
        let core = FakeCore()
        core.silent = true
        let client = RPCClient(transport: core)
        // The core never answers, so close must fail the waiter.
        let pending = Task { try await client.call("hello") }
        try await Task.sleep(for: .milliseconds(50))
        await client.close()
        await #expect(throws: RPCError.closed) { try await pending.value }
    }
}

