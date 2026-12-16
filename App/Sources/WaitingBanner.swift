import HerdrKit
import SwiftUI
import UIKit

/// While you're in one terminal, another agent that needs you slides in from the top with its
/// question and the answers, so you can keep it going without leaving. Swipe it up (or ✕) to
/// put it aside; a new prompt from that agent brings it back.
struct WaitingBanner: View {
    @Environment(AppModel.self) private var model
    /// The row open on screen: it never announces itself.
    let current: String
    @State private var sending = false
    /// How far the card is dragged; back to 0 by itself when the drag ends or the system cancels it.
    @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.25))) private var drag: CGFloat = 0
    /// The buttons ignore taps while the card slides in under a moving thumb.
    @State private var armed = false

    private var waiting: [Row] {
        // Not one already in front of the person on a Mac they're using (`MacFocus`), and not
        // an offline machine's last snapshot (nobody's asking any more).
        model.rows.filter { $0.item.attention == .needsYou && !$0.isOffline && !model.answered.contains($0.promptKey) && $0.agentKey != current && !model.bannerDismissed.contains(Self.key($0))
            && !model.focusedOnMacs.contains($0.agentKey) }
    }

    /// One prompt: the agent, its turn and which dialog. A new prompt gets a new key.
    static func key(_ row: Row) -> String { row.promptKey }

    var body: some View {
        VStack {
            if let row = waiting.first {
                card(row, more: waiting.count - 1)
                    .id(Self.key(row))
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .offset(y: min(0, drag))
                    .gesture(
                        // Measured in the screen's space, not the card's: the card moves with
                        // the drag, so its own space would feed the offset back and jitter.
                        DragGesture(coordinateSpace: .global)
                            .updating($drag, body: { value, drag, _ in drag = value.translation.height })
                            .onEnded { value in
                                if value.translation.height < -30 { dismiss(row) }
                            }
                    )
                    .task(id: Self.key(row)) { await model.loadMenu(for: row) }
                    .onAppear {
                        UINotificationFeedbackGenerator().notificationOccurred(.warning)
                        armed = false
                        Task {
                            try? await Task.sleep(for: .milliseconds(600))
                            armed = true
                        }
                    }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .animation(.spring(duration: 0.35), value: waiting.first.map(Self.key))
    }

    private func card(_ row: Row, more: Int) -> some View {
        let item = row.item
        let menu = item.blocked?.status.kind == "permission" ? nil : model.menu(for: row)
        let msg = item.blocked?.status.msg ?? "Waiting on you"
        let question = menu == nil ? msg : Choices.withoutOptionList(msg)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(.orange).frame(width: 8, height: 8)
                Text(item.terminal.displayName).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(row.machine.split(separator: ".").first.map(String.init) ?? row.machine)
                    .font(.caption).foregroundStyle(.secondary)
                if more > 0 {
                    Text("+\(more) more").font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
                Spacer()
                Button { dismiss(row) } label: {
                    Image(systemName: "xmark").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Not now")
            }
            // All of it, scrolling when long: Approve must never sit under a cut-off command.
            ScrollView {
                Text(question)
                    .font(TerminalFont.font(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: 150)
            .fixedSize(horizontal: false, vertical: true)
            if let menu {
                MenuButtons(menu: menu) { answer(.choose($0.n, key: menu.key), row) }
                    .disabled(sending || !armed)
                    .opacity(sending ? 0.5 : 1)
            }
            HStack(spacing: 8) {
                if item.blocked?.status.kind == "permission" {
                    AnswerCap(title: "Approve", systemImage: "checkmark", tint: .green, filled: true) { answer(.approve, row) }
                    AnswerCap(title: "Deny", systemImage: "xmark", tint: .red) { answer(.deny, row) }
                }
                Spacer()
                AnswerCap(title: "Open", systemImage: "arrow.up.forward.square") { model.openRequest = row }
            }
            .disabled(sending || !armed)
            .opacity(sending ? 0.5 : 1)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .accessibilityIdentifier("waiting-banner")
    }

    private func dismiss(_ row: Row) {
        withAnimation(.spring(duration: 0.3)) { _ = model.bannerDismissed.insert(Self.key(row)) }
    }

    private func answer(_ answer: Answer, _ row: Row) {
        sending = true
        Task {
            await model.answer(answer, to: row)
            sending = false
        }
    }
}
