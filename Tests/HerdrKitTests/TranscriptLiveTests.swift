#if os(macOS)
import Foundation
import Testing
@testable import HerdrKit

/// Finds and reads a Claude Code agent's transcript through this Mac's real core, the way the
/// phone does (read-only). Prints counts only, never what was said. Run with HERDR_PROBE=1;
/// needs a Claude Code agent running in a herdr terminal here (or on a machine the core reaches).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["HERDR_PROBE"] == "1"))
struct TranscriptLiveTests {
    @Test func readsARealTranscript() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        try await client.start()
        let list = Launch.terminals(inList: try await client.call("terminal.list", [:]))
        let agents = list.filter { $0.state == "live" && $0.status?.app == Transcript.claudeApp }
        print("probe: \(agents.count) Claude Code agent(s) of \(list.count) terminal(s)")
        var parsed = 0
        // Another machine's first, when the core reaches one: read there with `on`.
        for terminal in agents.sorted(by: { $0.machine != nil && $1.machine == nil }).prefix(4) {
            var cursor = Transcript.Cursor(budget: 1_000_000)
            guard let read = try await client.transcript(terminal.address, known: nil, from: nil, budget: cursor.budget) else {
                print("probe: \(terminal.address): no transcript found")
                continue
            }
            let (lines, _) = cursor.take(read)
            let c = Transcript.Conversation(lines: lines)
            print("probe: \(terminal.address) found by \(read.how), \(read.size) bytes, read \(read.bytes.count) from \(read.start)"
                + ": \(lines.count) lines → \(Self.counts(c)); final answer \(c.finalAnswer.map { "\($0.count) chars" } ?? "none")")
            // Reading on from where it stopped brings only what was added since.
            let next = try await client.transcript(terminal.address, known: cursor.path, from: cursor.offset, budget: cursor.budget)
            print("probe: \(terminal.address) read on from \(cursor.offset ?? -1): \(next?.bytes.count ?? -1) new bytes, same file \(next?.path == read.path)")
            #expect(next?.start == cursor.offset || next?.path != read.path)
            if !c.entries.isEmpty { parsed += 1 }
        }
        #expect(agents.isEmpty || parsed > 0)
        await client.close()
    }

    /// Parses this Mac's most recent transcript files whole (read locally, not through the core):
    /// every entry id is unique, and how long a megabyte takes. Counts only.
    @Test func parsesRecentTranscriptsWhole() throws {
        let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey])?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "jsonl" && !$0.path.contains("/subagents/") } ?? [])
            .sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for file in files.prefix(12) {
            let data = try Data(contentsOf: file)
            let started = Date()
            let c = Transcript.Conversation(lines: String(decoding: data, as: UTF8.self).split(separator: "\n"))
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            print("probe: \(data.count / 1024) KB in \(ms) ms → \(Self.counts(c))")
            #expect(Set(c.entries.map(\.id)).count == c.entries.count)
        }
    }

    static func counts(_ c: Transcript.Conversation) -> String {
        var n = [0, 0, 0, 0, 0]
        for e in c.entries {
            switch e.kind {
            case .user: n[0] += 1
            case .assistant: n[1] += 1
            case .tool: n[2] += 1
            case .agent: n[3] += 1
            case .note: n[4] += 1
            }
        }
        return "\(n[0]) prompts, \(n[1]) replies, \(n[2]) tool calls, \(n[3]) sub-agents, \(n[4]) notes"
    }
}
#endif
