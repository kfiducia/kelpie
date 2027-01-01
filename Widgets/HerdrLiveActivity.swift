import ActivityKit
import HerdrKit
import SwiftUI
import WidgetKit

/// The Live Activity on the Lock Screen and in the Dynamic Island. The app updates it while it's
/// in front; the Mac's sender pushes updates after that (without `top`, which isn't encrypted).
/// Past its stale date (15 minutes after the last update) it dims and says how old it is.
struct HerdrLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HerdrActivityAttributes.self) { context in
            LockScreenActivity(state: context.state, stale: context.isStale)
                .padding()
                .activityBackgroundTint(nil)
                .widgetURL(GlanceLink.activityURL)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    CountLine(count: state.needsYou, word: "need you", color: GlanceColor.needsYou)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 0) {
                        CountLine(count: state.working, word: "working", color: GlanceColor.working)
                        CountLine(count: state.done, word: "done", color: GlanceColor.done)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let top = state.top {
                            Text(top).font(.subheadline).lineLimit(2).privacySensitive()
                        }
                        UpdatedLine(state: state, stale: context.isStale).font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(context.isStale ? 0.6 : 1)
                }
            } compactLeading: {
                Label("\(state.needsYou)", systemImage: "exclamationmark.bubble")
                    .foregroundStyle(state.needsYou > 0 ? GlanceColor.needsYou : .secondary)
                    .monospacedDigit()
            } compactTrailing: {
                Label("\(state.working)", systemImage: "gearshape.2")
                    .foregroundStyle(state.working > 0 ? GlanceColor.working : .secondary)
                    .monospacedDigit()
            } minimal: {
                Text("\(state.needsYou > 0 ? state.needsYou : state.working)")
                    .foregroundStyle(state.needsYou > 0 ? GlanceColor.needsYou : GlanceColor.working)
                    .monospacedDigit()
            }
            .widgetURL(GlanceLink.activityURL)
            .keylineTint(state.needsYou > 0 ? GlanceColor.needsYou : GlanceColor.working)
        }
    }
}

struct LockScreenActivity: View {
    let state: GlanceState
    let stale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 16) {
                Label("Kelpie", systemImage: "terminal").font(.caption.weight(.semibold))
                    .foregroundStyle(state.needsYou > 0 ? GlanceColor.needsYou : .secondary)
                Spacer()
                UpdatedLine(state: state, stale: stale).font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 16) {
                CountLine(count: state.needsYou, word: "need you", color: GlanceColor.needsYou)
                CountLine(count: state.working, word: "working", color: GlanceColor.working)
                CountLine(count: state.done, word: "done", color: GlanceColor.done)
            }
            if let top = state.top {
                Text(top).font(.subheadline).lineLimit(1).privacySensitive()
            }
        }
        .opacity(stale ? 0.6 : 1)
    }
}
