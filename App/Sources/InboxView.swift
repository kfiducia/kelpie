import HerdrKit
import SwiftUI

/// Every agent on every machine, the ones waiting on you first.
struct InboxView: View {
    @Environment(AppModel.self) private var model
    @State private var addingMachine = false
    @State private var discoveringVia: String?
    @State private var startingSession = false
    @State private var peeking: Row?
    /// The session the close dialog asks about.
    @State private var closing: Row?
    /// Snooze, mark and command sheets (AgentActions.swift).
    @State private var acting = AgentActing()
    @State private var showSnoozed = false
    /// "status" (needs you, errors, finished, working, idle) or "space" (the desk's spaces).
    @AppStorage("inbox.groupBy") private var groupBy = "status"

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            List {
                PlanUsageRow()
                DiscoverRow(discoveringVia: $discoveringVia)
                if model.rows.isEmpty {
                    ContentUnavailableView("No agents yet", systemImage: "terminal",
                                           description: Text(emptyText))
                }
                // Whatever the grouping, who's waiting on you comes first.
                section("Needs you", .needsYou)
                if groupBy == "space" {
                    spaceSections
                } else {
                    section("Errors", .error)
                    section("Finished", .doneUnseen)
                    section("Working", .working)
                    section("Idle", .idle)
                }
                snoozedSection
                offlineSection
            }
            .listStyle(.insetGrouped)
            // Grouping by space: read the desks' spaces once on switching, and as machines connect.
            .task(id: groupBy == "space" ? model.machines.map(\.host).filter { model.links[$0] == .live } : []) {
                if groupBy == "space" { await model.refreshSpaces() }
            }
            .navigationTitle(model.needsYouCount > 0 ? "\(model.needsYouCount) need you" : "Kelpie")
            .refreshable {
                model.disconnectAll()
                await model.connectAll()
                // The spinner waits a moment for machines to settle, not for one that's asleep.
                _ = await model.waitUntil(.seconds(4)) { model.links.values.allSatisfy { $0 != .connecting } }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { MachinesMenu(addingMachine: $addingMachine, discoveringVia: $discoveringVia) }
                ToolbarItem(placement: .topBarTrailing) { ConnectionBadge() }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Group by", selection: $groupBy) {
                            Label("Status", systemImage: "list.bullet").tag("status")
                            Label("Space", systemImage: "square.grid.2x2").tag("space")
                        }
                    } label: {
                        Image(systemName: groupBy == "space" ? "square.grid.2x2" : "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityIdentifier("group-by")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { startingSession = true } label: { Image(systemName: "plus") }
                        .accessibilityIdentifier("new-session")
                        .disabled(!model.links.values.contains(.live))
                }
            }
            .closeSessionDialog($closing)
            .agentActionSheets($acting, closing: $closing)
            .sheet(isPresented: $startingSession) { NavigationStack { NewSessionView() } }
            .sheet(isPresented: $addingMachine) { NavigationStack { SetupView() } }
            .sheet(item: Binding(get: { discoveringVia.map(Via.init) }, set: { discoveringVia = $0?.id })) { via in
                NavigationStack { DiscoverView(via: via.id) }
            }
            // Pushed, not a cover: the edge swipe goes back. (`peeking` keeps the row as opened.)
            .navigationDestination(isPresented: Binding(get: { peeking != nil }, set: { if !$0 { peeking = nil } })) {
                // .id: a notification for another agent replaces the screen (and its session).
                if let peeking { AgentScreen(row: peeking).id(peeking.id) }
            }
            // A notification's Open goes straight to its terminal.
            .onChange(of: model.openRequest) { _, row in
                guard let row else { return }
                peeking = row
                model.openRequest = nil
            }
            .alert("Kelpie", isPresented: .constant(model.lastError != nil), presenting: model.lastError) { _ in
                Button("OK") { model.lastError = nil }
            } message: { Text($0) }
        }
    }

    private var emptyText: String {
        let failed = model.failures.map { host, why in "\(host): \(why)" }.sorted()
        if !failed.isEmpty { return failed.joined(separator: "\n") }
        if model.links.values.contains(.connecting) { return "Connecting…" }
        return "Pull down to connect."
    }

    @ViewBuilder
    private func section(_ title: String, _ attention: Attention) -> some View {
        // Parked and snoozed ones have their own section (a waiting one is never either).
        let rows = model.rows.filter { $0.item.attention == attention && !$0.item.isAside && !$0.isOffline }
        if !rows.isEmpty {
            Section(title) {
                ForEach(rows) { row in agentRow(row) }
            }
        }
    }

    /// Everything not waiting on you and not set aside, by the desk's space its tab is in, most
    /// urgent first within each (the order `rows` already has); agents in no space last.
    @ViewBuilder
    private var spaceSections: some View {
        let rows = model.rows.filter { $0.item.attention != .needsYou && !$0.item.isAside && !$0.isOffline }
        let groups = SpaceGroups.group(rows, space: { ($0.machine, SpaceGroups.spaceID($0.item.terminal.labels)) },
                                       spaces: model.layoutSpaces)
        // By the space itself, so a section keeps its rows' swipe and animation state as groups
        // come, go or get their names.
        ForEach(groups, id: \.key) { group in
            Section(group.title ?? "No space") {
                ForEach(group.items) { row in agentRow(row) }
            }
        }
    }

    /// Parked and snoozed agents: hidden but a tap away, folded like the desktop's (snoozed
    /// soonest back first, then the latest parked). Always shown while it holds any, with its
    /// count; starts folded each launch. Each row keeps every action (open, unpark, close…).
    @ViewBuilder
    private var snoozedSection: some View {
        let rows = model.rows.filter { $0.item.isAside && !$0.isOffline }.sorted { AttentionItem.asideOrder($0.item, $1.item) }
        if !rows.isEmpty {
            Section {
                DisclosureGroup(isExpanded: $showSnoozed) {
                    ForEach(rows) { row in agentRow(row) }
                } label: {
                    Label("Parked & snoozed (\(rows.count))", systemImage: "moon.zzz")
                }
                .accessibilityIdentifier("parked")
            }
        }
    }

    /// Agents on machines that are offline: what was last seen there, greyed out at the bottom.
    /// Nothing on them can be answered or opened until their machine is back.
    @ViewBuilder
    private var offlineSection: some View {
        let rows = model.rows.filter(\.isOffline).sorted { ($0.item.terminal.machine ?? $0.machine, $0.item.id) < ($1.item.terminal.machine ?? $1.machine, $1.item.id) }
        if !rows.isEmpty {
            Section {
                ForEach(rows) { row in AgentRow(row: row) }
            } header: {
                Label("Offline (\(rows.count))", systemImage: "wifi.slash")
            } footer: {
                Text("Last seen on machines that are asleep or out of reach. They come back on their own when the machine does.")
            }
            .accessibilityIdentifier("offline")
        }
    }

    private func agentRow(_ row: Row) -> some View {
        AgentRow(row: row)
            .contentShape(Rectangle())
            .onTapGesture {
                model.markSeen(row)
                peeking = row
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) { AgentMarkSwipes(row: row, acting: $acting) }
            // Not `.destructive`: that role slides the row away before the dialog asks.
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button { closing = row } label: { Label("Close", systemImage: "xmark") }
                    .tint(.red)
                    .accessibilityIdentifier("close-session")
            }
            .contextMenu {
                AgentMarkMenu(row: row, acting: $acting)
                Divider()
                Button("Close session", systemImage: "xmark.circle", role: .destructive) { closing = row }
            }
    }
}

struct AgentRow: View {
    @Environment(AppModel.self) private var model
    let row: Row
    @State private var reply = ""
    @State private var sending = false

    private var item: AttentionItem { row.item }
    private var terminal: Terminal { item.terminal }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(title).font(.headline).lineLimit(1)
                AgentMarkBadges(item: item)
                Spacer()
                Text(place).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let since = row.offlineSince {
                Label(offlineWords(since), systemImage: "wifi.slash")
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            } else if let age = Age.of(terminal, now: model.now) {
                Text(stateWords + " " + age + ([.working, .needsYou].contains(item.attention) ? "" : " ago"))
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            if row.isOffline {
                // Its last words only: a question on a machine that's gone can't be answered.
                if let words = item.status?.msg ?? item.status?.title, words != title {
                    Text(words).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            } else if let question = item.blocked?.status.msg ?? (item.attention == .needsYou ? "Waiting on you" : nil) {
                Text(menu == nil ? question : Choices.withoutOptionList(question))
                    .font(TerminalFont.font(size: 14))
                    .fixedSize(horizontal: false, vertical: true)
            } else if let answer = model.transcripts.answer(for: row) {
                // What a finished Claude Code agent said last, in place of its status words.
                Text(inlineMarkdown(answer)).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            } else if let words = item.status?.msg ?? item.status?.title, words != title {
                Text(words).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            if item.attention == .needsYou && !row.isOffline {
                if model.answered.contains(row.promptKey) {
                    Label("Answered", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
                } else {
                    actions
                }
            }
        }
        .padding(.vertical, 4)
        .opacity(row.isOffline ? 0.55 : 1)
        .task(id: item.attention == .needsYou && !row.isOffline ? row.promptKey : nil) { await model.loadMenu(for: row) }
        .task(id: Transcripts.wantsAnswer(row) && !row.isOffline ? Transcripts.key(row) : nil) {
            model.transcripts.loadAnswer(for: row, model: model)
        }
    }

    /// "sixteen offline since 3:12 PM" (or since a day, when it's been longer).
    private func offlineWords(_ since: Date) -> String {
        let machine = Reach.firstHop(terminal.address) ?? model.coreLabel(row.machine)
        guard since > .distantPast else { return machine + " offline" }
        let today = Calendar.current.isDateInToday(since)
        return machine + " offline since " + since.formatted(today ? .dateTime.hour().minute() : .dateTime.weekday().hour().minute())
    }

    /// The options on the waiting session's screen, when it's a menu one key answers.
    private var menu: Choices? {
        item.blocked?.status.kind == "permission" ? nil : model.menu(for: row)
    }

    @ViewBuilder
    private var actions: some View {
        switch item.blocked?.status.kind {
        case "permission":
            HStack(spacing: 8) {
                AnswerCap(title: "Approve", systemImage: "checkmark", tint: .green, filled: true) { send(.approve) }
                AnswerCap(title: "Deny", systemImage: "xmark", tint: .red) { send(.deny) }
                Spacer()
            }
            .disabled(sending)
            .opacity(sending ? 0.5 : 1)
        // A menu on screen: its options only. A typed reply ends in Enter, which would pick
        // whatever option the cursor is on; to write something else, open the terminal.
        case _ where menu != nil:
            if let menu {
                MenuButtons(menu: menu) { send(.choose($0.n, key: menu.key)) }
                    .disabled(sending)
                    .opacity(sending ? 0.5 : 1)
            }
        case "question":
            HStack {
                TextField("Reply", text: $reply, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(TerminalFont.font(size: 15))
                    .autocorrectionDisabled()
                Button { send(.reply(reply)) } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .buttonStyle(.plain)
                    .foregroundStyle(reply.isEmpty ? Color.secondary : Color.accentColor)
                    .disabled(reply.isEmpty || sending)
            }
        default:
            Text("Open the terminal to answer this one.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func send(_ answer: Answer) {
        sending = true
        Task {
            await model.answer(answer, to: row)
            sending = false
            reply = ""
        }
    }

    private var title: String { terminal.displayName }

    private var stateWords: String {
        switch item.attention {
        case .needsYou: "waiting"
        case .error: "error"
        case .doneUnseen, .idle: "done"
        case .working: "working"
        }
    }

    private var place: String {
        let folder = (terminal.cwd as NSString).lastPathComponent
        return [terminal.machine ?? row.machine.components(separatedBy: ".").first, folder]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var color: Color {
        switch item.attention {
        case .needsYou: .orange
        case .error: .red
        case .doneUnseen: .green
        case .working: .blue
        case .idle: .gray
        }
    }
}

/// A host name as a sheet item.
private struct Via: Identifiable { let id: String }

struct MachinesMenu: View {
    @Environment(AppModel.self) private var model
    @Binding var addingMachine: Bool
    @Binding var discoveringVia: String?

    var body: some View {
        Menu {
            ForEach(model.machines, id: \.host) { machine in
                let status = MachineStatus(machine.host, in: model)
                Menu {
                    // Why it is away or can't connect, and when it was last heard.
                    if let detail = status.detail { Text(detail) }
                    Button("Reconnect") {
                        model.disconnect(machine.host)
                        Task { await model.connectAll() }
                    }
                    Button("Add the machines it knows…", systemImage: "point.3.connected.trianglepath.dotted") {
                        discoveringVia = machine.host
                    }
                    .disabled(model.links[machine.host] != .live)
                    Button("Remove", role: .destructive) { model.remove(machine.host) }
                } label: {
                    // "sixteen · Away": one line, so it reads the same in every iOS menu.
                    Label("\(model.coreLabel(machine.host)) · \(status.label)", systemImage: status.symbol)
                }
            }
            // Straight from the top of the menu, not only in each machine's own menu.
            ForEach(model.discoverable, id: \.via) { offer in
                Button {
                    discoveringVia = offer.via
                } label: {
                    Label("Add the \(offer.names.count) \(Discovery.shortName(offer.via)) knows…", systemImage: "point.3.connected.trianglepath.dotted")
                }
            }
            Button { addingMachine = true } label: { Label("Add a machine", systemImage: "plus") }
            LiveActivityToggle()
            Text(model.relayStatus.line)
        } label: {
            // Only a problem the person must fix; an asleep laptop isn't one.
            Image(systemName: model.needsYou.isEmpty ? "desktopcomputer" : "exclamationmark.triangle")
        }
    }
}
