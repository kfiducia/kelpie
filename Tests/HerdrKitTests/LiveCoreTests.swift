#if os(macOS)
import Foundation
import Testing
@testable import HerdrKit

/// Against the real herdr-core on this Mac, through `hc connect`.
/// Read-only: it never types into a terminal. Run with HERDR_LIVE=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["HERDR_LIVE"] == "1"))
struct LiveCoreTests {
    @Test func helloAndSnapshotFromTheRealCore() async throws {
        let client = RPCClient(transport: try ProcessTransport())
        await client.start()
        let hello = try await client.hello()
        #expect(hello.features.contains("events"))
        #expect(hello.methods.contains("terminal.keys"))

        let (snapshot, notes) = try await client.subscribe()
        var board = AttentionBoard()
        board.apply(snapshot)
        #expect(!snapshot.terminals.isEmpty)

        // The core sends a heartbeat every 15 s; wait for any notification.
        var first: CoreNotification?
        for await note in notes { first = note; break }
        #expect(first != nil)
        await client.close()
    }
}
#endif
