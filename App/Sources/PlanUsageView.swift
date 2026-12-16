import HerdrKit
import SwiftUI

/// Claude plan usage at the top of the list, as the desktop's status bar shows it:
/// "5h 34% · wk 19%", amber from 75%, red from 90%. Tap for resets and how old the reading is.
struct PlanUsageRow: View {
    @Environment(AppModel.self) private var model
    @State private var open = false

    var body: some View {
        let accounts = model.planLimits
        if let summary = PlanLimits.summary(accounts, now: model.now) {
            DisclosureGroup(isExpanded: $open) {
                ForEach(accounts.map { $0.current(model.now) }) { account in
                    VStack(alignment: .leading, spacing: 6) {
                        if accounts.count > 1 {
                            Text(account.label.isEmpty ? "Account" : account.label).font(.subheadline.weight(.semibold))
                        }
                        UsageBar(title: "5-hour", window: account.fiveHour, now: model.now)
                        UsageBar(title: "Weekly", window: account.weekly, now: model.now)
                        Text("As of \(PlanLimits.ago(account.at, now: model.now))\(account.from.isEmpty ? "" : " (from \(account.from))")")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            } label: {
                Label {
                    Text(summary.words + (summary.old ? " (old)" : ""))
                        .font(.subheadline).monospacedDigit()
                        .foregroundStyle(summary.old ? .secondary : .primary)
                } icon: {
                    Image(systemName: "gauge.with.dots.needle.50percent").foregroundStyle(color(summary.tone))
                }
            }
            .accessibilityIdentifier("plan-usage")
        }
    }

    private func color(_ tone: PlanLimits.Tone) -> Color {
        switch tone {
        case .normal: .secondary
        case .warn: .orange
        case .high: .red
        }
    }
}

private struct UsageBar: View {
    let title: String
    let window: PlanLimits.Window?
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text([window == nil ? "no reading yet" : PlanLimits.percent(window) + " used", PlanLimits.resetWords(window, now: now)]
                    .filter { !$0.isEmpty }.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            ProgressView(value: Double(window?.used ?? 0), total: 100)
                .tint(tint)
        }
    }

    private var tint: Color {
        let used = window?.used ?? 0
        return used >= 90 ? .red : used >= 75 ? .orange : .accentColor
    }
}
