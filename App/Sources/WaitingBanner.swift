import HerdrKit
import SwiftUI
import UIKit

/// While you're in one terminal, another agent that needs you slides in from the top with its
/// question and the answers, so you can keep it going without leaving. Swipe it up (or ✕) to
/// put it aside.
///
/// It announces news, once: a prompt that came up while the app was in front, and that you
/// haven't seen yet in the list, on its own screen or on this banner (`PromptsSeen`). Showing it
/// counts as seen: the card stays (across terminal, chat and other agents' screens) until put
/// aside, answered or gone, and never comes back after that.
struct WaitingBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    /// The row open on screen: it never announces itself.
    let current: String
    @State private var sending = false
    /// How far the card is dragged; back to 0 by itself when the drag ends or the system cancels it.
    @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.25))) private var drag: CGFloat = 0
    /// The buttons ignore taps while the card slides in under a moving thumb.
    @State private var armed = false
    /// This banner has looked once with the app in front (to tell a card carried over from the
    /// screen before from one appearing now).
    @State private var looked = false
    /// The prompt on the card (`Row.seenKey`): it stays until put aside, answered or gone, though
    /// it's marked seen as it appears. On the model, so switching terminal and chat (or agents)
    /// keeps it.
    private var showing: String? {
        get { model.bannerShowing }
        nonmutating set { model.bannerShowing = newValue }
    }

    /// Every waiting row, with whether the banner has anything to offer for it
    /// (`PromptsSeen.offers`): only from a live list loaded this visit (not the last visit's
    /// snapshot on coming back), and not one already answered here, an offline machine's last
    /// snapshot (nobody's asking any more), or one in front of the person on a Mac they're
    /// using (`MacFocus`).
    private var prompts: [(row: Row, prompt: PromptsSeen.Waiting)] {
        model.rows.filter { $0.item.attention == .needsYou }.map { row in
            let answered = model.answered.contains(row.promptKey)
            let open = PromptsSeen.offers(live: model.links[row.machine] == .live,
                                          loadedThisVisit: model.listedThisVisit.contains(row.machine),
                                          offline: row.isOffline, answered: answered,
                                          focusedOnMac: model.focusedOnMacs.contains(row.agentKey))
            return (row, PromptsSeen.Waiting(key: row.seenKey, agent: row.agentKey, waiting: open, answered: answered))
        }
    }

    private var pick: PromptsSeen.Pick? {
        model.promptsSeen.banner(prompts.map(\.prompt), open: current, showing: showing)
    }

    /// The open agent's own waiting prompts: on screen here, so seen.
    private var here: [String] {
        prompts.filter { $0.prompt.agent == current }.map(\.prompt.key)
    }

    var body: some View {
        let pick = pick
        VStack {
            // Drawn from `showing` (set as the card is announced), not from the pick being old
            // news: a card on show never waits on a second change to appear.
            if let pick, let key = showing, pick.key == key, !pick.hidden,
               let row = prompts.first(where: { $0.prompt.key == key })?.row {
                card(row, more: pick.more)
                    .id(pick.key)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .offset(y: min(0, drag))
                    .gesture(
                        // Measured in the screen's space, not the card's: the card moves with
                        // the drag, so its own space would feed the offset back and jitter.
                        DragGesture(coordinateSpace: .global)
                            .updating($drag, body: { value, drag, _ in drag = value.translation.height })
                            .onEnded { value in
                                if value.translation.height < -30 { dismiss() }
                            }
                    )
                    // By `promptKey`, as the menus are stored: a republished status is read again.
                    .task(id: row.promptKey) { await model.loadMenu(for: row) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .animation(.spring(duration: 0.35), value: pick)
        // A prompt the banner hasn't shown: show it, announce it (the one haptic) and mark it
        // seen. Only while the app is in front, so nothing is used up unseen.
        .onChange(of: scenePhase == .active ? pick : nil, initial: true) { _, pick in
            // Away (locked, Control Center): the card stays as it is for coming back.
            guard scenePhase == .active else { return }
            let first = !looked
            looked = true
            if let pick, !pick.isNew {
                // Carried over from the screen before and on show: already in place, nothing
                // slides in, so its buttons work at once. Any other card goes through `arm`.
                if first, !pick.hidden, pick.key == showing { armed = true }
                return
            }
            showing = nil
            guard let pick, let row = prompts.first(where: { $0.prompt.key == pick.key })?.row else { return }
            showing = pick.key
            model.markPromptsSeen([row])
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            arm()
        }
        // The card on show dropped from the seen set by a list a moment behind (while it still
        // waits): marked again, so putting it aside doesn't bring it straight back as news.
        .onChange(of: scenePhase == .active ? showing.map(model.promptsSeen.contains) : nil) { _, seen in
            guard seen == false, let row = prompts.first(where: { $0.prompt.key == showing })?.row,
                  row.item.attention == .needsYou else { return }
            model.markPromptsSeen([row])
        }
        // A held card back on offer slides in again (quietly): its buttons wait the same beat.
        .onChange(of: pick?.hidden) { was, now in if was == true, now == false { arm() } }
        .onChange(of: scenePhase == .active ? here : [], initial: true) { _, keys in
            guard !keys.isEmpty else { return }
            model.markPromptsSeen(model.rows.filter { $0.agentKey == current })
        }
    }

    private func card(_ row: Row, more: Int) -> some View {
        let item = row.item
        // An ask (herdr-ask) has no dialog: its question, and Open to reply in the list or terminal.
        let menu = item.blocked == nil || item.blocked?.status.kind == "permission" ? nil : model.menu(for: row)
        let msg = item.ask?.text ?? item.blocked?.status.msg ?? "Waiting on you"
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
                Button { dismiss() } label: {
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
            if let detail = model.promptDetail(for: row) { PromptDetail(text: detail) }
            let state = model.answerStates[row.promptKey]
            if let state { AnswerStateLabel(state: state) }
            if let menu, state == nil {
                MenuButtons(menu: menu) { answer(.choose($0.n, key: menu.key), row) }
                    .disabled(sending || !armed)
                    .opacity(sending ? 0.5 : 1)
            }
            HStack(spacing: 8) {
                if item.blocked?.status.kind == "permission", state == nil {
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

    /// The buttons ignore taps for a moment while the card slides in under a moving thumb.
    private func arm() {
        armed = false
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            armed = true
        }
    }

    /// "Not now": it's seen already, so it doesn't come back; the next new one (if any) follows.
    private func dismiss() {
        withAnimation(.spring(duration: 0.3)) { showing = nil }
    }

    private func answer(_ answer: Answer, _ row: Row) {
        sending = true
        Task {
            await model.answer(answer, to: row)
            sending = false
        }
    }
}
