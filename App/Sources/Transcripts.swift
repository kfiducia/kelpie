import Foundation
import HerdrKit
import Observation

/// The final answer each finished Claude Code agent's row shows: the last thing it said in its
/// last turn, read from its transcript (`Transcript`) once per turn, a few rows at a time.
@MainActor @Observable
final class Transcripts {
    /// Shortened final answers by row and turn (`key`).
    private(set) var answers: [String: String] = [:]
    /// When each was last asked for, so a row that scrolls in and out doesn't ask again (a miss
    /// is tried again after a minute: the last line may not have been written yet).
    @ObservationIgnored private var asked: [String: Date] = [:]
    /// One read after another per machine, so a list full of finished agents doesn't fire them
    /// all at once, and a machine that's slow to answer holds up only its own rows.
    @ObservationIgnored private var queues: [String: Task<Void, Never>] = [:]

    /// The end of the file: enough for a turn's last answer, small enough for cellular.
    nonisolated static let tailBudget = 256 * 1024

    nonisolated static func key(_ row: Row) -> String { row.id + "|" + String(row.item.terminal.turn) }

    /// A finished or idle Claude Code agent: the only rows with an answer to show.
    nonisolated static func wantsAnswer(_ row: Row) -> Bool {
        [.doneUnseen, .idle].contains(row.item.attention) && row.item.terminal.status?.app == Transcript.claudeApp
    }

    func answer(for row: Row) -> String? { answers[Self.key(row)] }

    /// Reads a row's final answer in the background, once for its turn. Never waits for it.
    func loadAnswer(for row: Row, model: AppModel) {
        let key = Self.key(row)
        guard Self.wantsAnswer(row), answers[key] == nil,
              asked[key].map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        asked[key] = Date()
        let previous = queues[row.machine]
        let address = row.item.terminal.address
        queues[row.machine] = Task { [weak self, weak model] in
            await previous?.value
            guard let client = model?.client(for: row.machine) else {
                self?.asked[key] = nil
                return
            }
            guard let text = await Self.finalAnswer(client, address) else { return }
            self?.store(Transcript.short(text), for: key, keeping: model?.rows ?? [])
        }
    }

    private func store(_ answer: String, for key: String, keeping rows: [Row]) {
        answers[key] = answer
        // Old turns and closed sessions go.
        if answers.count > 150 {
            let live = Set(rows.map(Self.key))
            answers = answers.filter { live.contains($0.key) }
            asked = asked.filter { live.contains($0.key) }
        }
    }

    /// Off the main actor: the parse of the file's end is the slow part.
    nonisolated private static func finalAnswer(_ client: FramedClient, _ address: String) async -> String? {
        guard let read = try? await client.transcript(address, known: nil, from: nil, budget: tailBudget) else { return nil }
        var cursor = Transcript.Cursor(budget: tailBudget)
        return Transcript.Conversation(lines: cursor.take(read).lines).finalAnswer
    }
}
