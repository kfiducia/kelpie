import HerdrKit
import SwiftUI
import UIKit

/// Every agent on every machine, the ones waiting on you first.
struct InboxView: View {
    @Environment(AppModel.self) private var model
    @Environment(DemoSession.self) private var demo
    @Environment(\.scenePhase) private var scenePhase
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
    /// The order within each section (the parked one keeps the desk's).
    @AppStorage("inbox.sort") private var sort = InboxSort.newest

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            List {
                if model.isDemo { DemoBanner() }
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
            // Inline: the large title took a whole row above the list for a word the person knows.
            .navigationBarTitleDisplayMode(.inline)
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
                        .pickerStyle(.inline)
                        Picker("Sort by", selection: $sort) {
                            ForEach(InboxSort.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Image(systemName: groupBy == "space" ? "square.grid.2x2" : "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("Group and sort")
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
            .sheet(isPresented: $startingSession) { NavigationStack { NewSessionView(defaults: model.defaults) } }
            .sheet(isPresented: $addingMachine) { NavigationStack { AddMachineView(showsClose: true) } }
            // "Add a machine" from inside the demo left it: open the scanner in the real model.
            .task(id: demo.addMachineAfterExit) {
                guard demo.addMachineAfterExit, !model.isDemo else { return }
                demo.addMachineAfterExit = false
                addingMachine = true
            }
            .sheet(item: Binding(get: { discoveringVia.map(Via.init) }, set: { discoveringVia = $0?.id })) { via in
                NavigationStack { DiscoverView(via: via.id) }
            }
            // Pushed, not a cover: the edge swipe goes back. (`peeking` keeps the row as opened.)
            .navigationDestination(isPresented: Binding(get: { peeking != nil }, set: { if !$0 { peeking = nil } })) {
                // .id: a notification for another agent replaces the screen (and its session).
                if let peeking { AgentScreen(row: peeking, defaults: model.defaults).id(peeking.id) }
            }
            // Waiting prompts the list shows, really in front of the person: seen, so a
            // terminal's banner won't announce them afterwards. Not while a terminal is pushed
            // over it, or a sheet or dialog covers it (New session goes straight on into the new
            // terminal: a prompt that came up meanwhile was never seen). Checked every half
            // second while it waits, so a sheet still sliding away counts as up, a sheet's own
            // Open (straight into a terminal) cancels it, and a dialog the rows or menus put up
            // (which this view can't see) is waited out.
            .task(id: scenePhase == .active && peeking == nil && !covered ? listedPrompts : []) {
                guard !listedPrompts.isEmpty else { return }
                while true {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard scenePhase == .active, peeking == nil, !covered else { return }
                    if !Self.anythingPresented { break }
                }
                model.markPromptsSeen(model.rows.filter { $0.item.attention == .needsYou && !$0.isOffline })
                // The list showed them: a banner card from before has nothing left to say.
                model.bannerShowing = nil
            }
            // Back to the list from an agent's screen: its banner card ends there, so the next
            // screen opened doesn't start with an old one. (Terminal and chat of one agent share
            // the screen, so switching between them keeps it.)
            .onChange(of: peeking == nil) { _, back in if back { model.bannerShowing = nil } }
            // A notification's Open goes straight to its terminal.
            .onChange(of: model.openRequest) { _, row in
                guard let row else { return }
                peeking = row
                model.openRequest = nil
            }
            .alert("Kelpie", isPresented: .constant(model.lastError != nil), presenting: model.lastError) { _ in
                Button("OK") { model.lastError = nil }
            } message: { Text($0) }
            // A start that failed after New session was closed. Waits while it's open again.
            .alert("New session",
                   isPresented: Binding(get: { model.startNotice != nil && !startingSession },
                                        set: { if !$0 && !startingSession { model.startNotice = nil } }),
                   presenting: model.startNotice) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0) }
        }
    }

    /// One of this list's own sheets, dialogs or alerts is up (or asked for).
    private var covered: Bool {
        startingSession || addingMachine || discoveringVia != nil || closing != nil
            || acting.snoozing != nil || acting.pickingTime != nil || acting.commanding != nil
            || model.lastError != nil || model.removalNotice != nil || model.startNotice != nil
    }

    /// Anything presented over the app's window: a sheet, cover, dialog or alert, including the
    /// ones the list's rows and menus put up themselves (the machines menu's Remove and Unlink
    /// dialogs live in their own view, so they're caught here).
    private static var anythingPresented: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            .contains { $0.isKeyWindow && $0.rootViewController?.presentedViewController != nil }
    }

    /// The "Needs you" section's prompts (`Row.seenKey`).
    private var listedPrompts: [String] {
        model.rows.filter { $0.item.attention == .needsYou && !$0.isOffline }.map(\.seenKey)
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
            .sorted { sort.precedes($0.item, $1.item) }
        if !rows.isEmpty {
            Section(title) {
                ForEach(rows) { row in agentRow(row) }
            }
        }
    }

    /// Everything not waiting on you and not set aside, by the desk's space its tab is in, most
    /// urgent first within each, then by the chosen sort; agents in no space last.
    @ViewBuilder
    private var spaceSections: some View {
        let rows = model.rows.filter { $0.item.attention != .needsYou && !$0.item.isAside && !$0.isOffline }
            .sorted { sort.precedesByUrgency($0.item, $1.item) }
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
        // Machine by machine, then by the chosen sort.
        let rows = model.rows.filter(\.isOffline).sorted {
            let (a, b) = ($0.item.terminal.machine ?? $0.machine, $1.item.terminal.machine ?? $1.machine)
            return a != b ? a < b : sort.precedes($0.item, $1.item)
        }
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
                indicator
                // What runs there (Claude Code, pi, vim…), as the desktop shows it; a shell has none.
                if let program = Programs.program(for: terminal) { ProgramTile(program: program) }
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
            } else if let question = item.ask?.text ?? item.blocked?.status.msg ?? (item.attention == .needsYou ? "Waiting on you" : nil) {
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
                if let detail = model.promptDetail(for: row) { PromptDetail(text: detail) }
                if model.answered.contains(row.promptKey) {
                    Label("Answered", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
                } else if let state = model.answerStates[row.promptKey] {
                    AnswerStateLabel(state: state)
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
        // An ask has no dialog to offer options for: its reply is a normal message.
        item.blocked == nil ? nil : (item.blocked?.status.kind == "permission" ? nil : model.menu(for: row))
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
        // An ask (herdr-ask) waits for a reply as a normal message: type it and press Enter,
        // as in the terminal. Sent only once a fresh read shows the same ask still standing.
        case _ where item.ask != nil:
            let empty = reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            HStack {
                // One line (`replyToAsk` refuses line breaks): Return can't add one here.
                TextField("Reply", text: $reply)
                    .textFieldStyle(.roundedBorder)
                    .font(TerminalFont.font(size: 15))
                    .autocorrectionDisabled()
                Button { sendAsk(reply) } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .buttonStyle(.plain)
                    .foregroundStyle(empty ? Color.secondary : Color.accentColor)
                    .disabled(empty || sending)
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

    /// Replies to a standing ask: the text, then Enter. The agent picks it up on the turn it
    /// asked on (fleet's ask flow). What was typed stays when it isn't sent.
    private func sendAsk(_ text: String) {
        sending = true
        Task {
            if await model.replyToAsk(text, to: row) { reply = "" }
            sending = false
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

    /// As the desktop board: working is a green spinner, so a row that's moving looks it.
    /// Finished and not yet seen is a blue check (green is taken by working); idle is a grey dot.
    @ViewBuilder
    private var indicator: some View {
        Group {
            switch item.attention {
            case .working where !row.isOffline:
                WorkingSpinner(color: .green)
            case .doneUnseen:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(.blue)
            default:
                Circle().fill(color).frame(width: 9, height: 9)
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }

    private var color: Color {
        switch item.attention {
        case .needsYou: .orange
        case .error: .red
        case .doneUnseen: .blue
        case .working: .green
        case .idle: .gray
        }
    }
}

/// A host name as a sheet item.
private struct Via: Identifiable { let id: String }

struct MachinesMenu: View {
    /// "0.1.17 (3) · TestFlight": which build this is, and how it got here.
    static let buildLine = BuildInfo.line(
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
        channel: BuildInfo.channel(receiptName: Bundle.main.appStoreReceiptURL?.lastPathComponent,
                                   hasProvisioningProfile: Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") != nil))

    @Environment(AppModel.self) private var model
    @Environment(DemoSession.self) private var demo
    @State private var tryingDemo = false
    /// In the demo: asking to leave it to add a machine.
    @State private var leavingToAdd = false
    @State private var showingActivityLog = false
    @Binding var addingMachine: Bool
    @Binding var discoveringVia: String?
    /// A Mac being removed whose other Macs still have it added in Herdr: asks whether to unlink it too.
    @State private var removing: (host: String, offer: Unlink.Offer)?
    /// A removed Mac whose unlink the person wants to run without waiting for its push record.
    @State private var unlinkingNow: AppModel.PendingUnlinkRef?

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
                    if !model.isDemo {
                        Button("Add the machines it knows…", systemImage: "point.3.connected.trianglepath.dotted") {
                            discoveringVia = machine.host
                        }
                        .disabled(model.links[machine.host] != .live)
                        Button("Remove", role: .destructive) {
                            // Unlinking is opt-in: asked only when another connected Mac has it added.
                            if let offer = model.unlinkOffer(for: machine.host) {
                                removing = (machine.host, offer)
                            } else {
                                model.remove(machine.host)
                            }
                        }
                    }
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
            if model.isDemo {
                Text("Demo: sample data, nothing is connected")
                if demo.canExit {
                    Button("Exit demo", systemImage: "arrow.uturn.backward") { demo.exit() }
                    // No pairing inside the demo: leave it first, then the scanner opens in the real app.
                    // (The launch switch's demo has no way out, so no Add a machine there.)
                    Button("Add a machine...", systemImage: "plus") { leavingToAdd = true }
                }
                Text("Kelpie \(Self.buildLine)")
            } else {
            Button { addingMachine = true } label: { Label("Add a machine", systemImage: "plus") }
            Button { tryingDemo = true } label: { Label("Try the demo…", systemImage: "play.circle") }
            LiveActivityToggle()
            Button("Live Activity log…", systemImage: "list.bullet.rectangle") { showingActivityLog = true }
            Text("Kelpie \(Self.buildLine)")
            Text(model.relayStatus.line)
            if !model.relayRevoking.isEmpty {
                Text("Push relay: still revoking the alerts of \(model.relayRevokingNames.joined(separator: ", ")) (retrying until the relay confirms)")
            }
            ForEach(model.alertExpiryLines, id: \.self) { Text($0) }
            ForEach(model.alertStatusLines, id: \.self) { Text($0) }
            ForEach(model.unreachedRemovedLines, id: \.self) { Text($0) }
            ForEach(model.pendingUnlinkLines, id: \.self) { Text($0) }
            // A wait for the push record may never end (nothing reaches that Mac any more).
            ForEach(model.unlinksWaitingForRecord) { ref in
                Button("Unlink \(ref.name) now anyway", systemImage: "scissors") { unlinkingNow = ref }
            }
            ForEach(model.pendingUnlinkRefs) { ref in
                Button("Cancel unlinking \(ref.name)", systemImage: "xmark.circle") { model.cancelUnlink(ref.key) }
            }
            ForEach(model.unlinkLines, id: \.self) { Text($0) }
            ForEach(model.registrationSkippedLines, id: \.self) { Text($0) }
            if !model.unlinkLines.isEmpty {
                Button("Clear unlink notes", systemImage: "xmark") { model.clearUnlinkLines() }
            }
            if !model.relayRevokeFailed.isEmpty {
                Text("Push relay: couldn't revoke the token of \(model.relayRevokeFailedNames.joined(separator: ", ")); it can still push through the relay until the relay expires this phone's registration (about 60 days without a check-in)")
            }
            if model.sharedRevokeFailed {
                Text("Push relay: couldn't retire the shared token; Macs holding it can still push with it until the relay expires this phone's registration")
            }
            }
        } label: {
            // Only a problem the person must fix; an asleep laptop isn't one.
            Image(systemName: model.needsYou.isEmpty ? "desktopcomputer" : "exclamationmark.triangle")
        }
        .tryDemoDialog(isPresented: $tryingDemo)
        .confirmationDialog("Leave the demo to add a machine?", isPresented: $leavingToAdd, titleVisibility: .visible) {
            Button("Leave the demo") {
                demo.addMachineAfterExit = true
                demo.exit()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Machines are added in the real app, never inside the demo.")
        }
        .sheet(isPresented: $showingActivityLog) { NavigationStack { ActivityLogView() } }
        .confirmationDialog("Remove \(removing?.offer.core ?? "")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { pick in
            Button("Remove from this phone only", role: .destructive) { model.remove(pick.host) }
            Button(Unlink.actionTitle(pick.offer), role: .destructive) { model.remove(pick.host, unlink: pick.offer) }
            Button("Cancel", role: .cancel) {}
        } message: { pick in
            Text(Unlink.prompt(pick.offer))
        }
        .alert("Removed from this phone", isPresented: Binding(get: { model.removalNotice != nil },
                                                             set: { if !$0 { model.removalNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.removalNotice ?? "")
        }
        .confirmationDialog("Unlink \(unlinkingNow?.name ?? "") now?",
                            isPresented: Binding(get: { unlinkingNow != nil }, set: { if !$0 { unlinkingNow = nil } }),
                            titleVisibility: .visible, presenting: unlinkingNow) { ref in
            Button("Unlink now", role: .destructive) { model.unlinkNow(ref.key) }
            Button("Keep waiting", role: .cancel) {}
        } message: { ref in
            Text("This phone's push record on \(ref.name) may remain there, and once unlinked your other Macs can't reach \(ref.name) to delete it.")
        }
    }
}

/// A spinner that is drawn from the clock on every frame, so it can't stall: the system
/// `ProgressView` in a list row stops turning (or shows nothing) when the row is redrawn or
/// scrolled back in, because it keeps its animation as state the row doesn't give it back.
struct WorkingSpinner: View {
    let color: Color
    var size: CGFloat = 12

    var body: some View {
        TimelineView(.animation) { context in
            let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: size, height: size)
                .rotationEffect(.degrees(turn * 360))
        }
    }
}
