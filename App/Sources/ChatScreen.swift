import HerdrKit
import SwiftUI

/// What tapping an agent opens: its terminal, or (for Claude Code) the conversation read from its
/// transcript. `terminal.openAs` remembers the last one picked; each screen switches to the other.
struct AgentScreen: View {
    @Environment(AppModel.self) private var model
    let row: Row
    @AppStorage("terminal.openAs") private var openAs = "terminal"
    /// What's on show: from `openAs` at first (decided before anything shows, so a chat never
    /// attaches a terminal first), then by the switch buttons.
    @State private var chat: Bool
    /// Why the terminal shows when the chat was asked for.
    @State private var note: String?

    init(row: Row, defaults: UserDefaults) {
        self.row = row
        let wantsChat = defaults.string(forKey: "terminal.openAs") == "chat"
        let claude = row.item.terminal.status?.app == Transcript.claudeApp
        _chat = State(initialValue: wantsChat && claude)
        _note = State(initialValue: wantsChat && !claude ? "Chat is for Claude Code agents: showing the terminal." : nil)
    }

    private var live: Row { model.rows.first { $0.same(row) } ?? row }
    private var isClaude: Bool { live.item.terminal.status?.app == Transcript.claudeApp }

    var body: some View {
        Group {
            if chat {
                ChatScreen(row: row) { why in show(chat: false, note: why) }
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { show(chat: false) } label: { Image(systemName: "terminal") }
                                .accessibilityIdentifier("open-terminal")
                                .accessibilityLabel("Terminal")
                        }
                    }
            } else {
                TerminalScreen(row: row)
                    .toolbar {
                        if isClaude {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button { show(chat: true) } label: { Image(systemName: "text.bubble") }
                                    .accessibilityIdentifier("open-chat")
                                    .accessibilityLabel("Chat")
                            }
                        }
                    }
            }
        }
        // The title with the program's tile; `navigationTitle` (each screen's) stays for the back menu.
        .toolbar {
            ToolbarItem(placement: .principal) { ProgramTitle(terminal: live.item.terminal) }
        }
        .overlay(alignment: .bottom) {
            if let note {
                Text(note)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.horizontal, 16)
                    .padding(.bottom, 56)
                    .transition(.opacity)
                    .task(id: note) {
                        try? await Task.sleep(for: .seconds(4))
                        withAnimation { self.note = nil }
                    }
            }
        }
    }

    /// A tap remembers the choice for next time; a fallback (`note`) doesn't.
    private func show(chat: Bool, note: String? = nil) {
        if note == nil { openAs = chat ? "chat" : "terminal" }
        withAnimation {
            self.chat = chat
            self.note = note
        }
    }
}

/// A Claude Code agent's conversation, read from its transcript and kept up to date while open:
/// prompts and answers as bubbles, tool calls one line each, sub-agent runs as cards. When the
/// agent waits on you, its question and answers sit at the bottom, as on its row.
struct ChatScreen: View {
    @Environment(AppModel.self) private var model
    let row: Row
    /// Back to the terminal, saying why (no transcript).
    let fallBack: (String) -> Void
    @State private var feed = ChatFeed()
    /// This screen, for presence (`AppModel.viewing`).
    @State private var presenceToken = UUID()
    @State private var reply = ""
    @State private var sending = false
    /// Scrolled to the bottom: new messages keep it there.
    @State private var following = true
    @State private var open: Set<String> = []
    @Environment(\.scenePhase) private var scenePhase

    private var live: Row { model.rows.first { $0.same(row) } ?? row }
    private var working: Bool { live.item.attention == .working || live.item.attention == .needsYou }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if feed.cutHead {
                        Text("Earlier messages aren't loaded.").font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                    if feed.how == "newest" {
                        Text("Couldn't tell which conversation is this agent's: showing the newest in its folder.")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(feed.conversation.entries) { entry in
                        EntryView(entry: entry, working: working, open: $open)
                    }
                    if feed.loading {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                    Color.clear.frame(height: 1).id(Self.end)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 60
            } action: { _, atBottom in
                following = atBottom
            }
            .onChange(of: feed.version) {
                if following { proxy.scrollTo(Self.end, anchor: .bottom) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !following {
                    Button {
                        withAnimation { proxy.scrollTo(Self.end, anchor: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down").font(.body.weight(.semibold))
                            .frame(width: 36, height: 36)
                            .background(.regularMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(12)
                    .accessibilityLabel("Latest")
                }
            }
        }
        .overlay(alignment: .top) { WaitingBanner(current: row.agentKey) }
        .overlay {
            if let status = feed.status {
                Text(status).font(.footnote)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.thinMaterial, in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 6)
            }
        }
        .safeAreaInset(edge: .bottom) { bottom }
        .navigationTitle(row.item.terminal.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .alert("Kelpie", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } }),
               presenting: model.lastError) { _ in
            Button("OK") { model.lastError = nil }
        } message: { Text($0) }
        .onAppear {
            model.markSeen(row)
            model.viewing(row, open: true, screen: presenceToken)
        }
        .onDisappear { model.viewing(row, open: false, screen: presenceToken) }
        // Read here as much as in the terminal: not unread any more, here or on the desk. Once
        // the machine is connected, as the terminal does, so opening during a reconnect still clears it.
        .task {
            guard await model.awaitClient(for: row.machine, newerThan: -1) != nil else { return }
            model.opened(row)
        }
        // A turn that ends while this is on screen has been seen too (`herdr.seen`, once a turn).
        .onChange(of: live.item.terminal.turn) { if scenePhase == .active { model.opened(row) } }
        // Back from a lock or the background: the feed's read loop paused with the app, so
        // wake it now instead of waiting out the tick (and show "Reconnecting…" meanwhile).
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            feed.wake()
        }
        .task {
            await feed.follow(row, model: model) { why in fallBack(why) }
        }
    }

    private static let end = "chat-end"

    /// The waiting question with its answers (the row's own controls), or a reply field.
    @ViewBuilder
    private var bottom: some View {
        VStack(spacing: 0) {
            Divider()
            if live.item.attention == .needsYou {
                ScrollView {
                    AgentRow(row: live)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                }
                .frame(maxHeight: 280)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField(feed.gone ? "Claude Code has exited" : "Message", text: $reply, axis: .vertical)
                        .lineLimit(1...6)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("chat-reply")
                    Button(action: send) {
                        Image(systemName: sending ? "hourglass" : "arrow.up.circle.fill").font(.title2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(canSend ? Color.accentColor : Color.secondary)
                    .disabled(!canSend)
                    .accessibilityIdentifier("chat-send")
                    .accessibilityLabel("Send")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .background(.bar)
    }

    /// Only to Claude Code: once it has exited, the terminal may be at a shell prompt, which
    /// would run the text as a command.
    private var canSend: Bool {
        !sending && !feed.gone && live.item.terminal.status?.app == Transcript.claudeApp
            && !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Pasted and submitted like a typed message, only while the agent isn't on a dialog (the
    /// core refuses it then, so it can't answer one by accident; those use the controls above).
    private func send() {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let client = model.client(for: row.machine) else {
            if model.client(for: row.machine) == nil { model.lastError = "Not connected to \(row.machine)." }
            return
        }
        sending = true
        following = true
        Task {
            defer { sending = false }
            do {
                // Asked fresh, just before: never paste into a shell Claude Code has left.
                let now = try await client.call("terminal.get", ["terminal": .string(row.item.terminal.address)])
                guard Transcript.session(now).claude else {
                    model.lastError = "Not sent: Claude Code isn't running there any more."
                    return
                }
                try await client.prompt(text, terminal: row.item.terminal.address)
                reply = ""
            } catch RPCError.server(_, let message, _) {
                model.lastError = "Not sent: \(message)"
            } catch {
                model.lastError = "Not sent: \(error.localizedDescription)"
            }
        }
    }
}

/// Reads the transcript and follows it: the end of the file first, then only what's added,
/// every couple of seconds while the agent works (less often when it's idle).
@MainActor @Observable
final class ChatFeed {
    private(set) var conversation = Transcript.Conversation()
    /// Goes up with each change, for following the bottom.
    private(set) var version = 0
    private(set) var loading = true
    private(set) var status: String?
    private(set) var cutHead = false
    /// How the file was found (`Transcript.Read.how`).
    private(set) var how: String?
    /// Claude Code no longer runs there (it exited: the terminal may be back at a shell), so
    /// nothing is sent from the reply field. Cleared if it starts again.
    private(set) var gone = false
    @ObservationIgnored private var cursor = Transcript.Cursor(budget: ChatFeed.budget)
    /// The loop's current sleep, so coming back from a lock can read at once instead of
    /// waiting out up to 5 seconds of idle tick.
    @ObservationIgnored private var sleeping: Task<Void, Never>?

    /// The app came back to the front: end the current sleep, so the next read starts now.
    func wake() {
        sleeping?.cancel()
        sleeping = nil
    }

    /// The first read: the end of the file. Later reads take what's new, at most this much each.
    static let firstBudget = 1_000_000
    static let budget = 512 * 1024

    func follow(_ row: Row, model: AppModel, missing: (String) -> Void) async {
        let address = row.item.terminal.address
        var first = true
        /// First reads that failed (not "none found": the read itself), before giving up on it.
        var failures = 0
        while !Task.isCancelled {
            if let client = model.client(for: row.machine) {
                do {
                    let budget = first ? Self.firstBudget : Self.budget
                    let read = try await client.transcript(address, known: cursor.path, from: cursor.offset, budget: budget)
                    if let read {
                        await apply(read, asked: budget)
                        first = false
                        gone = false
                        status = nil
                    } else if first {
                        missing("No Claude Code conversation found for this agent: showing the terminal.")
                        return
                    } else {
                        // Claude Code exited. Keep what's shown; it may start again.
                        gone = true
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled { return }
                    if error is Transcript.ReadError, first {
                        failures += 1
                        if failures >= 3 {
                            missing("Couldn't read this agent's conversation: showing the terminal.")
                            return
                        }
                    }
                    status = "Reconnecting…"
                }
            } else {
                status = "Reconnecting…"
            }
            loading = false
            // A read that filled its budget (a long backlog) reads on at once.
            let behind = cursor.more
            let attention = model.rows.first { $0.same(row) }?.item.attention
            let working = attention == .working || attention == .needsYou
            let wait: Duration = behind ? .milliseconds(200) : working ? .seconds(2) : .seconds(5)
            sleeping = Task { try? await Task.sleep(for: wait) }
            await sleeping?.value
            sleeping = nil
        }
    }

    private func apply(_ read: Transcript.Read, asked: Int) async {
        let (conversation, cursor, reset) = await Self.parse(read, asked: asked, cursor: cursor, onto: self.conversation)
        self.cursor = cursor
        how = read.how
        cutHead = cursor.cutHead
        if reset || conversation != self.conversation {
            self.conversation = conversation
            version += 1
        }
    }

    /// Off the main actor: a first read can be a megabyte of JSON.
    nonisolated private static func parse(_ read: Transcript.Read, asked: Int, cursor: Transcript.Cursor,
                                          onto conversation: Transcript.Conversation) async -> (Transcript.Conversation, Transcript.Cursor, Bool) {
        var cursor = cursor
        let (lines, reset) = cursor.take(read, asked: asked)
        var conversation = reset ? Transcript.Conversation() : conversation
        conversation.add(lines)
        return (conversation, cursor, reset)
    }
}

/// One entry of the conversation.
private struct EntryView: View {
    let entry: Transcript.Conversation.Entry
    /// The agent is still at it: a call without a result is running (else it was cut short).
    let working: Bool
    @Binding var open: Set<String>

    private var isOpen: Bool { open.contains(entry.id) }

    var body: some View {
        switch entry.kind {
        case .user(let text):
            Text(text)
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 40)
        case .assistant(let text):
            MarkdownView(text: text)
                .padding(.trailing, 12)
        case .tool(let tool):
            toolLine(tool)
        case .agent(let agent):
            agentCard(agent)
        case .note(let words):
            Text(words).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
        }
    }

    private func toggle() {
        withAnimation(.snappy(duration: 0.2)) {
            if isOpen { open.remove(entry.id) } else { open.insert(entry.id) }
        }
    }

    private func toolLine(_ tool: Transcript.Conversation.Tool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: Self.icon(tool.name)).frame(width: 18).foregroundStyle(.secondary)
                    Text(tool.summary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if tool.failed {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                    } else if tool.result == nil && working {
                        ProgressView().controlSize(.mini)
                    }
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down").font(.caption2).foregroundStyle(.tertiary)
                }
                .font(.footnote)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isOpen ? "Hides the details" : "Shows the details")
            if isOpen {
                if !tool.detail.isEmpty { CodeBox(text: tool.detail) }
                if let result = tool.result, !result.isEmpty { CodeBox(text: result, tint: tool.failed ? .red : nil) }
            }
        }
        .padding(.vertical, 2)
    }

    private func agentCard(_ agent: Transcript.Conversation.Agent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "person.2.fill").foregroundStyle(.purple)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(agent.description).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text(agent.type).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    switch agent.state {
                    case .running:
                        if working { ProgressView().controlSize(.small) } else { Text("stopped").font(.caption2).foregroundStyle(.secondary) }
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isOpen {
                if !agent.prompt.isEmpty {
                    Text(agent.prompt).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let result = agent.result, !result.isEmpty {
                    Divider()
                    MarkdownView(text: result)
                }
            }
        }
        .padding(10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.purple.opacity(0.35)))
    }

    static func icon(_ tool: String) -> String {
        switch tool {
        case "Bash", "PowerShell": "terminal"
        case "Edit", "MultiEdit", "NotebookEdit", "Write": "pencil"
        case "Read": "doc.text"
        case "Grep", "Glob", "ToolSearch": "magnifyingglass"
        case "WebFetch", "WebSearch": "globe"
        case "TodoWrite": "checklist"
        case "AskUserQuestion": "questionmark.bubble"
        default: tool.hasPrefix("mcp__") ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }
}

/// An answer's markdown: paragraphs and lists with inline styling, headings, quotes, and code
/// blocks and tables monospaced, scrolling sideways rather than wrapping.
struct MarkdownView: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(Transcript.blocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let s):
                    Text(inlineMarkdown(s)).textSelection(.enabled)
                case .heading(let level, let s):
                    Text(inlineMarkdown(s)).font(level <= 1 ? .title3.bold() : level == 2 ? .headline : .subheadline.bold())
                case .code(_, let code):
                    CodeBox(text: code)
                case .table(let table):
                    CodeBox(text: table)
                case .quote(let s):
                    HStack(spacing: 8) {
                        Rectangle().fill(.secondary.opacity(0.5)).frame(width: 3)
                        Text(inlineMarkdown(s)).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                case .rule:
                    Divider()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Code or tool output: monospaced, as written, scrolling sideways.
private struct CodeBox: View {
    let text: String
    var tint: Color?

    var body: some View {
        ScrollView(.horizontal) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(tint ?? .primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
                .padding(8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Bold, italics, `code` and links in a line of markdown; as written if it doesn't parse.
func inlineMarkdown(_ s: String) -> AttributedString {
    (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
}
