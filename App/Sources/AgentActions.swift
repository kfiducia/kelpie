import HerdrKit
import SwiftUI

// Per-agent marks (unread, snooze, mute) and the command field. The marks are terminal labels
// the desktop's fleet sidebar reads too (`AgentLabels`), so they show on both.

extension AppModel {
    /// The row as the list has it now (fresher labels and status than a screen's copy).
    func current(_ row: Row) -> Row { rows.first { $0.same(row) } ?? row }

    func mark(_ mark: AgentMark, _ row: Row) async {
        let row = current(row)
        await setLabels(mark.changes(for: row.item.terminal, now: Date()), on: row)
    }

    /// The terminal is open on screen: it isn't unread any more, and its turn is seen
    /// (`herdr.seen`), here, on the desk and on the Live Activity; and a prompt it's waiting on is
    /// seen, so the banner never announces it later. Callers make sure the screen is really in
    /// front of someone (the app active), as the label's rules ask.
    func opened(_ row: Row) {
        let row = current(row)
        markPromptsSeen([row])
        // Its banner card has done its job: it doesn't come back after this screen.
        if bannerShowing.map({ PromptsSeen.agent(of: $0) == row.agentKey }) == true { bannerShowing = nil }
        let t = row.item.terminal
        let changes = AgentMark.opened(t.labels, turn: t.turn, now: Date())
        guard !changes.isEmpty else { return }
        Task { await setLabels(changes, on: row, quietly: true) }
    }

    /// Types a slash command into the agent (`sendCommand`). Nil when sent, else why not.
    func sendCommand(_ text: String, to row: Row) async -> String? {
        guard let client = client(for: row.machine) else { return "Not connected to \(row.machine)." }
        do {
            try await client.sendCommand(text, to: row.item.terminal.address)
            Diagnostics.note("sent a command to \(row.item.terminal.address) on \(row.machine)")
            return nil
        } catch let error as CommandError {
            return error.localizedDescription
        } catch RPCError.server(_, let message, _) {
            // The core refused it, e.g. a dialog came up after the check.
            return "Not sent: \(message)"
        } catch {
            return "Not sent: \(error.localizedDescription)"
        }
    }
}

/// Which sheet or dialog the marks have up, for one screen.
struct AgentActing {
    /// The snooze choices are up for this row.
    var snoozing: Row?
    /// Picking a time to snooze it until.
    var pickingTime: Row?
    /// The command field is up for this row.
    var commanding: Row?
}

/// The marks' dialogs and sheets. `closing` is the screen's close dialog, which `/close` opens.
private struct AgentActionSheets: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var acting: AgentActing
    @Binding var closing: Row?
    /// `/close` asked: the close dialog opens once the command sheet has gone.
    @State private var closeNext: Row?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                acting.snoozing.map { "Snooze \($0.item.terminal.displayName)" } ?? "",
                isPresented: Binding(get: { acting.snoozing != nil }, set: { if !$0 { acting.snoozing = nil } }),
                titleVisibility: .visible,
                presenting: acting.snoozing
            ) { row in
                ForEach(SnoozeChoice.menu, id: \.title) { choice in
                    Button(choice.title) { Task { await model.mark(.snooze(until: choice.until(from: Date())), row) } }
                }
                Button("Pick a time…") { pickTime(row) }
            } message: { _ in
                Text("It moves to Snoozed and its notifications wait, unless it needs you. The desktop sees it too.")
            }
            .sheet(item: $acting.pickingTime) { row in
                NavigationStack { SnoozeTimePicker(row: row) }
                    .presentationDetents([.medium, .large])
            }
            .sheet(item: $acting.commanding, onDismiss: {
                if let row = closeNext {
                    closeNext = nil
                    closing = row
                }
            }) { row in
                NavigationStack {
                    CommandSheet(row: row) {
                        closeNext = row
                        acting.commanding = nil
                    }
                }
                .presentationDetents([.medium, .large])
            }
    }
}

/// Opens the time picker once the dialog or menu it was chosen from has gone: a sheet asked
/// for while one is still closing can be dropped without a word.
@MainActor
private func later(_ open: @escaping @MainActor () -> Void) {
    Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(400))
        open()
    }
}

extension AgentActionSheets {
    fileprivate func pickTime(_ row: Row) { later { acting.pickingTime = row } }
}

extension View {
    func agentActionSheets(_ acting: Binding<AgentActing>, closing: Binding<Row?>) -> some View {
        modifier(AgentActionSheets(acting: acting, closing: closing))
    }
}

/// The marks in a row's long-press menu.
struct AgentMarkMenu: View {
    @Environment(AppModel.self) private var model
    let row: Row
    @Binding var acting: AgentActing

    var body: some View {
        let item = row.item
        Button(item.unread ? "Mark read" : "Mark unread", systemImage: item.unread ? "envelope.open" : "envelope.badge") {
            Task { await model.mark(item.unread ? .markRead : .markUnread, row) }
        }
        if item.isSnoozed {
            Button("Unsnooze", systemImage: "sun.max") { Task { await model.mark(.unsnooze, row) } }
        } else {
            Menu("Snooze", systemImage: "moon.zzz") {
                ForEach(SnoozeChoice.menu, id: \.title) { choice in
                    Button(choice.title) { Task { await model.mark(.snooze(until: choice.until(from: Date())), row) } }
                }
                Button("Pick a time…") { later { acting.pickingTime = row } }
            }
        }
        if item.isParked {
            Button("Unpark", systemImage: "arrow.uturn.backward") { Task { await model.mark(.unpark, row) } }
        } else {
            Button("Park", systemImage: "parkingsign") { Task { await model.mark(.park, row) } }
                .disabled(AgentMark.parkRefusal(item) != nil)
        }
        Button(item.muted ? "Unmute" : "Mute", systemImage: item.muted ? "bell" : "bell.slash") {
            Task { await model.mark(item.muted ? .unmute : .mute, row) }
        }
        Button("Command…", systemImage: "slash.circle") { later { acting.commanding = row } }
        Divider()
        ShowOnMacMenu(row: row)
    }
}

/// "Show on Mac" (the Mac in use, else the agent's own) and "Show on…" each connected Mac.
struct ShowOnMacMenu: View {
    @Environment(AppModel.self) private var model
    let row: Row

    var body: some View {
        let macs = model.showableMacs
        if !macs.isEmpty {
            Button("Show on Mac", systemImage: "macwindow") { Task { await model.showOnMac(row) } }
            if macs.count > 1 {
                Menu("Show on…", systemImage: "macwindow.on.rectangle") {
                    ForEach(macs, id: \.host) { mac in
                        Button(mac.name) { Task { await model.showOnMac(row, on: mac.host) } }
                    }
                }
            }
        }
    }
}

/// A row's leading swipe: read or unread, and snooze. (Close is on the trailing edge.)
struct AgentMarkSwipes: View {
    @Environment(AppModel.self) private var model
    let row: Row
    @Binding var acting: AgentActing

    var body: some View {
        let item = row.item
        Button { Task { await model.mark(item.unread ? .markRead : .markUnread, row) } } label: {
            Label(item.unread ? "Read" : "Unread", systemImage: item.unread ? "envelope.open" : "envelope.badge")
        }
        .tint(.blue)
        .accessibilityIdentifier("mark-unread")
        Button {
            if item.isParked { Task { await model.mark(.unpark, row) } }
            else if item.isSnoozed { Task { await model.mark(.unsnooze, row) } }
            else { acting.snoozing = row }
        } label: {
            if item.isParked { Label("Unpark", systemImage: "arrow.uturn.backward") }
            else { Label(item.isSnoozed ? "Unsnooze" : "Snooze", systemImage: item.isSnoozed ? "sun.max" : "moon.zzz") }
        }
        .tint(.indigo)
        .accessibilityIdentifier("snooze")
    }
}

/// A row's marks beside its title: the unread dot, muted, and until when it's snoozed.
struct AgentMarkBadges: View {
    let item: AttentionItem

    var body: some View {
        HStack(spacing: 4) {
            if item.muted {
                Image(systemName: "bell.slash").font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("Muted")
            }
            if item.isParked, !item.isSnoozed {
                Image(systemName: "parkingsign").font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("Parked")
            }
            if let until = item.snoozedUntil {
                Label(Self.when(until), systemImage: "moon.zzz").font(.caption).foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon).lineLimit(1)
                    .accessibilityLabel("Snoozed until \(Self.when(until))")
            }
            if item.unread {
                Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                    .accessibilityLabel("Unread")
            }
        }
    }

    /// "14:30" today, else "Sat 09:00".
    static func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

/// Snooze until a time of your own.
private struct SnoozeTimePicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let row: Row
    @State private var until = SnoozeChoice.tomorrow.until(from: Date())

    var body: some View {
        Form {
            DatePicker("Until", selection: $until, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.graphical)
        }
        .navigationTitle("Snooze \(row.item.terminal.displayName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Snooze") {
                    let until = until
                    Task { await model.mark(.snooze(until: until), row) }
                    dismiss()
                }
                .disabled(until <= Date())
            }
        }
    }
}

/// A command line for one agent: `/` offers the app's commands and Claude Code's. App commands
/// act here; any other `/word` is typed into the agent with Enter, never into a waiting dialog.
struct CommandSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let row: Row
    /// `/close`: the screen asks before closing, once this sheet has gone.
    let close: () -> Void
    @State private var line = "/"
    @State private var problem: String?
    @State private var running = false
    @FocusState private var focused: Bool

    private var live: Row { model.current(row) }

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("/command", text: $line)
                        .font(TerminalFont.font(size: 16))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.send)
                        .focused($focused)
                        .onSubmit(run)
                        .accessibilityIdentifier("command-field")
                    Button(action: run) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .buttonStyle(.plain)
                        .foregroundStyle(line.count > 1 ? Color.accentColor : Color.secondary)
                        .disabled(line.count < 2 || running)
                }
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(.red)
                } else if live.item.attention == .needsYou {
                    Text("It's waiting on you: answer that first to send it a command. /unread, /snooze and the others still work.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            let suggestions = QuickCommand.suggestions(for: line)
            if !suggestions.isEmpty {
                Section {
                    ForEach(suggestions) { s in
                        Button {
                            line = s.text
                            problem = nil
                        } label: {
                            HStack {
                                Text(s.text.trimmingCharacters(in: .whitespaces)).font(TerminalFont.font(size: 15))
                                Spacer()
                                Text(s.hint).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                } footer: {
                    Text("Anything else starting with / is typed into the agent, then Enter.")
                }
            }
        }
        .navigationTitle(row.item.terminal.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
        .onAppear { focused = true }
        .onChange(of: line) { _, _ in problem = nil }
    }

    private func run() {
        guard !running else { return }
        let command: QuickCommand
        do { command = try QuickCommand.parse(line) } catch {
            problem = error.localizedDescription
            return
        }
        switch command {
        case .close:
            close()
        case .mark(let mark):
            if mark == .park, let why = AgentMark.parkRefusal(live.item) {
                problem = why
                return
            }
            Task { await model.mark(mark, live) }
            dismiss()
        case .send(let text):
            running = true
            Task {
                let why = await model.sendCommand(text, to: live)
                running = false
                if let why { problem = why } else { dismiss() }
            }
        }
    }
}
