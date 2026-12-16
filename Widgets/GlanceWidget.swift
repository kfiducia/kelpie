import HerdrKit
import SwiftUI
import WidgetKit

/// The Home and Lock Screen widgets: what the app (and the notification extension) last wrote to
/// the App Group. The app reloads the timelines whenever it writes, so there's nothing to poll.
struct GlanceEntry: TimelineEntry {
    let date: Date
    let snapshot: GlanceSnapshot
    var state: GlanceState { snapshot.state }
    var stale: Bool { state.isStale(now: date) }
}

struct GlanceProvider: TimelineProvider {
    func placeholder(in context: Context) -> GlanceEntry {
        GlanceEntry(date: .now, snapshot: GlanceSnapshot(agents: ["a/t1": .needsYou, "a/t2": .working, "a/t3": .working, "a/t4": .done],
                                                         top: "fix-auth: Allow Bash(rm -rf build)?", updatedMs: UInt64(Date.now.timeIntervalSince1970 * 1000)))
    }

    func getSnapshot(in context: Context, completion: @escaping (GlanceEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : entry(at: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GlanceEntry>) -> Void) {
        let now = GlanceEntry(date: .now, snapshot: GlanceStore().load() ?? GlanceSnapshot())
        // A second entry when the counts go stale, so the widget says so without being reloaded.
        var entries = [now]
        if !now.stale { entries.append(GlanceEntry(date: now.state.staleDate, snapshot: now.snapshot)) }
        completion(Timeline(entries: entries, policy: .never))
    }

    private func entry(at date: Date) -> GlanceEntry {
        GlanceEntry(date: date, snapshot: GlanceStore().load() ?? GlanceSnapshot())
    }
}

struct GlanceWidget: Widget {
    static let kind = "HerdrGlance"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: GlanceProvider()) { entry in
            GlanceWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Agents")
        .description("Who needs you, who's working and who's done, across your machines.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct GlanceWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: GlanceEntry
    private var state: GlanceState { entry.state }

    var body: some View {
        content
            .widgetURL(GlanceLink.inbox.url)
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .accessoryCircular: circular
        case .accessoryRectangular: rectangular
        case .accessoryInline: inline
        case .systemMedium: medium
        default: small
        }
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Kelpie", systemImage: "terminal").font(.caption.weight(.semibold))
                .foregroundStyle(state.needsYou > 0 ? GlanceColor.needsYou : .secondary)
            CountsColumn(state: state)
            Spacer(minLength: 0)
            UpdatedLine(state: state, stale: entry.stale).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(entry.stale ? 0.6 : 1)
    }

    private var medium: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Kelpie", systemImage: "terminal").font(.caption.weight(.semibold))
                    .foregroundStyle(state.needsYou > 0 ? GlanceColor.needsYou : .secondary)
                CountsColumn(state: state)
            }
            VStack(alignment: .leading, spacing: 6) {
                if let top = entry.snapshot.top {
                    // Straight to the agent when the app can find it; the inbox otherwise.
                    Link(destination: entry.snapshot.topKey.map { GlanceLink.agent(key: $0).url } ?? GlanceLink.inbox.url) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Waiting longest").font(.caption2).foregroundStyle(GlanceColor.needsYou)
                            Text(top).font(.subheadline).lineLimit(3).privacySensitive()
                        }
                    }
                } else {
                    Text(state.working > 0 ? "Nothing waiting on you" : "All quiet")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                UpdatedLine(state: state, stale: entry.stale).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .opacity(entry.stale ? 0.6 : 1)
    }

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                // Waiting agents first; when none, how many are working.
                Image(systemName: state.needsYou > 0 ? "exclamationmark.bubble" : "gearshape.2")
                    .font(.caption2)
                Text("\(state.needsYou > 0 ? state.needsYou : state.working)")
                    .font(.title3.weight(.semibold)).monospacedDigit()
            }
        }
        .widgetAccentable()
        .opacity(entry.stale ? 0.5 : 1)
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(state.needsYou > 0 ? "\(state.needsYou) need you" : "Nothing waiting")
                .font(.headline).widgetAccentable()
            Text("\(state.working) working · \(state.done) done").font(.caption)
            if let top = state.top {
                Text(top).font(.caption).lineLimit(1).privacySensitive()
            } else {
                UpdatedLine(state: state, stale: entry.stale).font(.caption2).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(entry.stale ? 0.6 : 1)
    }

    private var inline: some View {
        Label(state.summary, systemImage: state.needsYou > 0 ? "exclamationmark.bubble" : "terminal")
    }
}
