#if os(macOS)
import Foundation
import Testing
@testable import HerdrKit

/// Watches this Mac's real event feed through the framed client for a while and reports what
/// the board did with each notification. Read-only. Run with HERDR_PROBE=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["HERDR_PROBE"] == "1"))
struct FeedProbeTests {
    @Test func whatTheFeedDelivers() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        try await client.start()
        let (snapshot, notes) = try await client.subscribe()
        var board = AttentionBoard()
        board.apply(snapshot)
        print("probe: snapshot seq \(snapshot.seq), \(snapshot.terminals.count) terminals, \(board.items.count) agents")
        let deadline = ContinuousClock.now + .seconds(40)
        var counts: [String: Int] = [:]
        for await note in notes {
            let type = note.params["type"]?.string ?? "-"
            let applied = board.apply(note)
            counts["\(note.method)/\(type)/\(applied ? "applied" : "skipped")", default: 0] += 1
            if note.method == "event", type == "status" {
                print("probe: status \(note.params["terminal"]?.string ?? "?") seq \(note.params["seq"]?.number ?? -1) → \(applied)")
            }
            if ContinuousClock.now > deadline { break }
        }
        print("probe: \(counts)")
        print("probe: agents now \(board.items.map { "\($0.id)=\($0.attention)" }.joined(separator: " "))")
        await client.close()
    }
}
#endif
