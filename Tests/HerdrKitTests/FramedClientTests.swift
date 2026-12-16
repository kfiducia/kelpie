import Foundation
import Testing
@testable import HerdrKit

@Suite struct FrameCodingTests {
    @Test func framesRoundTrip() {
        let frame = FramedClient.frame(7, .resize, FramedClient.le16(120) + FramedClient.le16(40))
        #expect(frame.count == 9 + 4)
        var buffer = frame + Data([1, 2]) // and the start of the next frame
        let (channel, kind, payload) = try! #require(FramedClient.takeFrame(&buffer))
        #expect(channel == 7)
        #expect(kind == FrameKind.resize.rawValue)
        #expect(payload == Data([120, 0, 40, 0]))
        #expect(buffer == Data([1, 2]))
        #expect(FramedClient.takeFrame(&buffer) == nil)
    }
}

/// A transport whose writes take a random time, like a busy link: order must survive.
final class SlowWrites: ByteTransport, @unchecked Sendable {
    let chunks: AsyncThrowingStream<Data, Error>
    private let sink: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var _written: [Data] = []
    var written: [Data] { lock.withLock { _written } }

    init() { (chunks, sink) = AsyncThrowingStream.makeStream() }

    func write(_ bytes: Data) async throws {
        try await Task.sleep(for: .microseconds(Int.random(in: 0...400)))
        lock.withLock { _written.append(bytes) }
    }

    func close() async { sink.finish() }
}

@Suite struct FrameOrderingTests {
    @Test func keystrokesReachTheWireInTheOrderTheyWereTyped() async throws {
        let transport = SlowWrites()
        let client = FramedClient(transport: transport)
        for i in 0..<200 {
            await client.input(5, Data([UInt8(i % 256)]))
        }
        await client.resize(5, cols: 80, rows: 24)
        await client.detach(5)
        try await Task.sleep(for: .milliseconds(500))
        let frames = transport.written
        #expect(frames.count == 202)
        let keys = frames.prefix(200).map { $0.last! }
        #expect(keys == (0..<200).map { UInt8($0 % 256) })
        #expect(frames[200][4] == FrameKind.resize.rawValue)
        #expect(frames[201][4] == FrameKind.close.rawValue)
    }
}

#if os(macOS)
/// Against this Mac's herdr-core over `hc connect`, framed. Run with HERDR_LIVE=1.
/// It types only into a `cat` terminal it starts itself, then kills and removes it.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDR_LIVE"] == "1"))
struct FramedClientLiveTests {
    @Test func callsFeedAndAnAttachedTerminalShareOneConnection() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        let hello = try await client.start()
        #expect(hello.features.contains("framed"))

        // Calls and the feed on the same connection.
        let (snapshot, _) = try await client.subscribe()
        #expect(!snapshot.terminals.isEmpty)
        let status = try await client.call("server.status", [:])
        #expect(status["version"] != nil)

        // Our own throwaway terminal.
        let run = try await client.call("terminal.run", [
            "argv": .array([.string("cat")]),
            "labels": .object(["herdr-mobile-test": .string("framed")]),
        ])
        let address = try #require(run["address"]?.string)
        defer {
            Task {
                _ = try? await client.call("terminal.kill", ["terminal": .string(address)])
                _ = try? await client.call("terminal.rm", ["terminal": .string(address)])
            }
        }

        let attached = try await client.attach(terminal: address, cols: 40, rows: 12, history: 0)
        #expect(attached.terminal.address == address)
        await client.input(attached.channel, Data("hello-from-phone\r".utf8))

        var seen = Data()
        for await event in attached.events {
            guard case .data(let bytes) = event else { break }
            seen.append(bytes)
            await client.credit(attached.channel, bytes.count)
            if String(decoding: seen, as: UTF8.self).contains("hello-from-phone") { break }
        }
        #expect(String(decoding: seen, as: UTF8.self).contains("hello-from-phone"))

        await client.resize(attached.channel, cols: 33, rows: 9)
        try await Task.sleep(for: .milliseconds(300))
        let after = try await client.callDecoding("terminal.get", ["terminal": .string(address)], as: Terminal.self)
        #expect(after.cols == 33 && after.rows == 9)

        await client.detach(attached.channel)
        _ = try await client.call("terminal.kill", ["terminal": .string(address)])
        _ = try? await client.call("terminal.rm", ["terminal": .string(address)])
        await client.close()
    }
}
#endif
