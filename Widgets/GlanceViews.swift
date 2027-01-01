import HerdrKit
import SwiftUI

/// The three counts' colours, as the list: waiting orange, working green (as on the desktop), finished blue.
enum GlanceColor {
    static let needsYou = Color.orange
    static let working = Color.green
    static let done = Color.blue
}

/// "2 need you", "5 working", "1 done": one count with its word.
struct CountLine: View {
    let count: Int
    let word: String
    let color: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(count)").font(.title2.weight(.semibold)).monospacedDigit()
                .foregroundStyle(count > 0 ? color : .secondary)
            Text(word).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct CountsColumn: View {
    let state: GlanceState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            CountLine(count: state.needsYou, word: "need you", color: GlanceColor.needsYou)
            CountLine(count: state.working, word: "working", color: GlanceColor.working)
            CountLine(count: state.done, word: "done", color: GlanceColor.done)
        }
    }
}

/// "updated 4 min ago", or a warning once the counts are old enough to be wrong.
struct UpdatedLine: View {
    let state: GlanceState
    let stale: Bool

    var body: some View {
        if state.updatedMs == 0 {
            Text("Open Kelpie to connect")
        } else {
            HStack(spacing: 3) {
                if stale { Image(systemName: "clock.badge.exclamationmark") }
                Text(stale ? "as of" : "updated")
                Text(state.updated, style: .relative)
                Text("ago")
            }
        }
    }
}

extension GlanceState {
    /// "2 need you · 5 working · 1 done", for one line.
    var summary: String {
        "\(needsYou) need you · \(working) working · \(done) done"
    }
}
