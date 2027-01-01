import HerdrKit
import SwiftUI
import UIKit

/// What the Live Activity said and what was true when the app looked, newest first (`ActivityLog`):
/// for finding out why it called when nothing needed you. Counts only.
struct ActivityLogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var log = ActivityLog()
    private let store = ActivityLogStore()

    var body: some View {
        List {
            if log.entries.isEmpty {
                ContentUnavailableView("Nothing logged yet", systemImage: "list.bullet.rectangle",
                                       description: Text("Entries appear once a Live Activity has been shown."))
            }
            ForEach(Array(log.entries.enumerated().reversed()), id: \.offset) { _, entry in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if entry.isFalseAlarm {
                        Image(systemName: "exclamationmark.triangle.fill").accessibilityLabel("False alarm")
                    }
                    Text(entry.line()).font(.caption.monospaced()).textSelection(.enabled)
                }
                .foregroundStyle(entry.isFalseAlarm ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            }
        }
        .navigationTitle("Live Activity log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = log.text() }
                Spacer()
                ShareLink(item: log.text())
                Spacer()
                Button("Clear", systemImage: "trash", role: .destructive) {
                    store.clear()
                    log = ActivityLog()
                }
            }
        }
        .onAppear { log = store.load() }
    }
}
