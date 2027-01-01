import HerdrKit
import SwiftUI

/// Starts a new session (an agent, a shell or a command) on a machine. Put in one of the
/// desktop's spaces, Herdr on that Mac opens it as a new tab there too.
struct NewSessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    /// The chosen target's id (`StartTarget.id`): a connected machine, or one reached through it.
    @State private var host: String = ""
    @State private var spaces: [Launch.Space] = []
    @State private var spaceID: String?
    /// What to run: one of `offered` (NewSessionMenu.swift).
    @State private var choice: NewSessionMenu.Choice
    /// The person's list (NewSessionSettings), read again when its sheet closes.
    @State private var chosen: [String]?
    /// The model's settings store (the demo's is a throwaway one).
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let chosen = NewSessionSettings.chosen(in: defaults)
        _chosen = State(initialValue: chosen)
        _choice = State(initialValue: NewSessionMenu.initial(
            NewSessionMenu.offered(chosen: chosen, installed: nil), preferred: NewSessionSettings.preferred(in: defaults)))
    }
    /// The agents the chosen machine has, when it has said.
    @State private var installed: Set<String>?
    /// The person tapped a chip on this sheet: their pick stays while it's offered.
    @State private var userPicked = false
    @State private var editingPrograms = false
    @State private var command = ""
    /// The folder row last chosen (home, the space's folder, a recent one): what Start sends
    /// unless "Other folder…" is chosen and filled in.
    @State private var picked = ""
    /// What's typed in "Other folder…", and whether that field is the choice (it was typed in
    /// or tapped since a row was). Empty, the row stays the choice.
    @State private var other = ""
    @State private var usingOther = false
    @FocusState private var otherFocused: Bool
    /// The folder last filled in from a space: a row the person picked isn't replaced.
    @State private var suggestedFolder = ""
    /// Folders typed into this form for this machine before (not a space's own), newest first.
    @State private var recents: [String] = []
    /// The folders the machine's terminals are in, live first (`FolderChoice.machineFolders`),
    /// as of opening the form or picking the machine, so rows don't move while choosing.
    @State private var machineFolders: [String] = []
    /// The machine's home folder (`/Users/k`), once its shell says; empty until then.
    @State private var home = ""

    /// The folder Start sends: the typed one when "Other folder…" is chosen and filled in,
    /// else the chosen row's.
    private var folder: String { otherChosen ? other : picked }
    private var otherChosen: Bool { usingOther && !other.trimmingCharacters(in: .whitespaces).isEmpty }
    @State private var loading = false
    @State private var starting = false
    /// The last Start's failure, shown in an alert.
    @State private var failure: StartFailure?
    @State private var showingFailure = false
    /// A start went unanswered and may still be running: no second Start from here, so it can't
    /// be started twice without looking at the list first.
    private var mayHaveStarted: Bool { failure?.mayHaveStarted == true }
    /// The model's hold on the chosen machine, which outlasts this sheet.
    private var block: StartGate.Block? { model.starts.block(host) }
    /// Why Start is disabled, to say at the top of the form. Not while this sheet's own start runs.
    private var held: String? {
        if starting { return nil }
        if let failure, failure.mayHaveStarted { return failure.message }
        return block?.message
    }
    /// Whether this sheet is still up, for a start that ends after it isn't.
    @State private var presence = SheetPresence()

    private final class SheetPresence {
        var shown = true
    }

    /// Connected machines first, then the machines they reach ("sixteen (via studio)").
    private var targets: [StartTarget] { model.startTargets }
    private var target: StartTarget? { targets.first { $0.id == host } }
    private var space: Launch.Space? { spaces.first { $0.id == spaceID } }

    var body: some View {
        ScrollViewReader { proxy in form(proxy) }
    }

    private func form(_ proxy: ScrollViewProxy) -> some View {
        Form {
            // Why Start is disabled, once the alert is gone. At the top, where it's seen.
            if let held {
                Section {
                    Text(held).foregroundStyle(.red)
                    Button("Back to the list") { dismiss() }
                }
                .id("start-held")
            }
            if targets.count > 1 {
                Picker("Machine", selection: $host) {
                    ForEach(targets) { Text($0.title).tag($0.id) }
                }
            }
            Section {
                runChips
                if NewSessionMenu.missing(choice, installed: installed) {
                    Text("\(choice.name) wasn't found on \(name). Start tries it anyway.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if choice == .command {
                    TextField("Command", text: $command)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            } header: {
                HStack {
                    Text("Run")
                    Spacer()
                    Button("Edit") { editingPrograms = true }
                        .font(.footnote)
                        .textCase(nil)
                        .accessibilityLabel("Choose the programs New session offers")
                        .accessibilityIdentifier("edit-programs")
                }
            }
            Section {
                if loading {
                    ProgressView()
                } else {
                    Picker("Space", selection: $spaceID) {
                        ForEach(spaces) { s in
                            Text(s.title).tag(Optional(s.id))
                        }
                        Text("None (phone only)").tag(String?.none)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            } header: {
                Text("Space on \(name)")
            } footer: {
                Text(spaceID == nil
                     ? "It runs on \(name) without a tab there; it still shows in this list."
                     : "Herdr on \(name) opens it as a new tab in this space.")
            }
            folderSection
        }
        .alert(failure?.title ?? "", isPresented: $showingFailure, presenting: failure) { failure in
            if failure.mayHaveStarted {
                Button("Back to the list") { dismiss() }
                Button("Stay here", role: .cancel) { withAnimation { proxy.scrollTo("start-held", anchor: .top) } }
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { failure in
            Text(failure.message)
        }
        .navigationTitle("New session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                if starting { ProgressView() } else {
                    Button("Start", action: start)
                        .disabled(mayHaveStarted || block != nil || host.isEmpty || loading || (choice == .command && command.trimmingCharacters(in: .whitespaces).isEmpty))
                }
            }
        }
        .interactiveDismissDisabled(starting)
        .onAppear {
            presence.shown = true
            if host.isEmpty { host = targets.first?.id ?? "" }
        }
        .onDisappear { presence.shown = false }
        // The chosen machine went away (its link dropped, or it was added directly meanwhile):
        // pick what's there rather than leave Start doing nothing.
        .onChange(of: targets.map(\.id)) { _, ids in
            if !ids.contains(host) { host = ids.first ?? "" }
        }
        .task(id: host) { await load() }
        .task(id: host) { recents = Self.recents(for: host, in: defaults) }
        // Which folder is home, so `/Users/k` shows as the Home row rather than as another.
        .task(id: host) {
            home = ""
            guard let target else { return }
            let found = await model.home(of: target.host, machine: target.machine)
            if !Task.isCancelled { home = found ?? "" }
        }
        // Learn early whether it's Windows (PowerShell, not sh), so Start doesn't wait on it.
        .task(id: host) { if let target { _ = try? await model.platform(of: target.host, machine: target.machine) } }
        .onChange(of: spaceID) { _, _ in suggest(space?.folder ?? "") }
        // The agents this machine has: what it said last time at once, then asked afresh if that
        // answer is over ten minutes old. Only ever adds chips, and marks the ones it lacks.
        .task(id: host) {
            guard let target else { return }
            installed = model.knownInstalledAgents(on: target.host, machine: target.machine)
            if let fresh = try? await model.installedAgents(on: target.host, machine: target.machine) { installed = fresh }
        }
        // The list changed (the machine's answer, another machine, Edit): follow the default until
        // the person taps a chip; after that, only a tapped chip that's gone moves the pick.
        .onChange(of: offered) { _, list in
            choice = NewSessionMenu.reselect(choice, in: list, preferred: NewSessionSettings.preferred(in: defaults), userPicked: userPicked)
        }
        .sheet(isPresented: $editingPrograms, onDismiss: {
            chosen = NewSessionSettings.chosen(in: defaults)
            // A new "Start with" applies at once, unless the person already picked a chip.
            choice = NewSessionMenu.reselect(choice, in: offered, preferred: NewSessionSettings.preferred(in: defaults), userPicked: userPicked)
        }) {
            NavigationStack { NewSessionSettingsView(defaults: defaults) }
        }
    }

    private var name: String { target?.name ?? "" }

    // MARK: - Run

    private var offered: [NewSessionMenu.Choice] {
        NewSessionMenu.offered(chosen: chosen, installed: installed)
    }

    /// One chip per program, with its tile: more than a segmented control holds, so it scrolls.
    private var runChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(offered) { c in
                    let picked = c == choice
                    // On the person's list but not found on this machine: kept (the check can
                    // miss what a start finds), dimmed and said so.
                    let missing = NewSessionMenu.missing(c, installed: installed)
                    Button {
                        choice = c
                        userPicked = true
                    } label: {
                        HStack(spacing: 6) {
                            ProgramTile(program: c.entry, size: 20)
                                .opacity(missing ? 0.45 : 1)
                            Text(c.name).font(.subheadline.weight(picked ? .semibold : .regular))
                                .foregroundStyle(missing ? .secondary : .primary)
                            if missing {
                                Image(systemName: "questionmark.circle").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.leading, 6).padding(.trailing, 10).padding(.vertical, 6)
                        .background(Capsule().fill(picked ? Color.accentColor.opacity(0.16) : Color(.tertiarySystemFill)))
                        .overlay(Capsule().strokeBorder(picked ? Color.accentColor : .clear, lineWidth: 1.5))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(c.name)
                    .accessibilityHint(missing ? "Not found on \(name)" : "")
                    .accessibilityAddTraits(picked ? .isSelected : [])
                    .accessibilityIdentifier("run-\(c.id)")
                }
            }
            .padding(.vertical, 2)
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
    }

    // MARK: - Folder

    /// The space's folder (unless it's home), home, the folders the machine's sessions are in
    /// and ones typed here before, and an empty "Other folder…" field for any other. Exactly one
    /// is checked, the one Start sends, and the footer says where it starts.
    private var folderSection: some View {
        let spaceFolder = space?.folder ?? ""
        let hasSpaceFolder = !FolderChoice.isHome(spaceFolder, home: home)
        var offered = FolderChoice.offered(machineFolders, typed: recents, spaceFolder: spaceFolder, home: home)
        // A row chosen before the list changed (another space picked) keeps its row and its mark.
        if !FolderChoice.isHome(picked, home: home), !FolderChoice.same(picked, spaceFolder, home: home),
           !offered.contains(where: { FolderChoice.same(picked, $0, home: home) }) {
            offered.insert(FolderChoice.normalized(picked), at: 0)
        }
        return Section {
            if hasSpaceFolder, let space {
                folderRow("\(space.title)'s folder", path: FolderChoice.abbreviated(spaceFolder, home: home),
                          sets: spaceFolder, id: "folder-space")
            }
            // `~`, not empty: an empty folder is one a space may still fill in.
            folderRow("Home", path: "~", sets: "~", id: "folder-home")
            ForEach(offered, id: \.self) { recent in
                folderRow(FolderChoice.title(recent, home: home), path: FolderChoice.abbreviated(recent, home: home),
                          sets: recent, id: "folder-recent")
            }
            otherFolderRow
        } header: {
            Text("Folder")
        } footer: {
            if !name.isEmpty {
                Text("Starts in \(Text(FolderChoice.describe(folder, home: home)).font(.footnote.monospaced()).bold()) on \(name).")
                    .accessibilityIdentifier("folder-destination")
            }
        }
    }

    /// Any other folder, typed in. It starts empty (the example is only a placeholder) and is
    /// the choice once something is typed; emptied again, the row chosen before is.
    private var otherFolderRow: some View {
        let typed = Binding(get: { other }, set: { other = $0; usingOther = true })
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Other folder…").foregroundStyle(.primary)
                TextField(FolderChoice.example(home: home), text: typed)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($otherFocused)
                    .accessibilityLabel("Other folder")
                    .accessibilityIdentifier("folder-field")
            }
            Spacer()
            if otherChosen { checkmark }
        }
        .contentShape(Rectangle())
        .onTapGesture { otherFocused = true }
        .onChange(of: otherFocused) { _, focused in if focused { usingOther = true } }
        .accessibilityAddTraits(otherChosen ? .isSelected : [])
    }

    private func folderRow(_ title: String, path: String, sets value: String, id: String) -> some View {
        let chosen = !otherChosen && FolderChoice.same(picked, value, home: home)
        return Button {
            picked = value
            usingOther = false
            otherFocused = false
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    Text(path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
                Spacer()
                if chosen { checkmark }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var checkmark: some View {
        Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
    }

    private static func recentsKey(_ host: String) -> String { "newSession.recentFolders." + host }

    private static func recents(for host: String, in defaults: UserDefaults) -> [String] {
        defaults.stringArray(forKey: recentsKey(host)) ?? []
    }

    private static func remember(_ folder: String, spaceFolder: String, home: String, for host: String, in defaults: UserDefaults) {
        let updated = FolderChoice.remembering(folder, in: recents(for: host, in: defaults), spaceFolder: spaceFolder, home: home)
        defaults.set(updated, forKey: recentsKey(host))
    }

    private func load() async {
        let asked = host
        guard let target else { return }
        // Folders belong to a machine: nothing picked on the last one carries over.
        spaces = []
        spaceID = nil
        picked = ""
        other = ""
        usingOther = false
        suggestedFolder = ""
        machineFolders = model.recentFolders(on: target.host, machine: target.machine)
        loading = true
        let found = await model.spaces(on: target.host, machine: target.machine)
        // Another machine was picked meanwhile: its own load fills the list.
        guard !Task.isCancelled, host == asked else { return }
        spaces = found
        // The first space with a folder, like the desktop's own default.
        spaceID = spaces.first(where: { !$0.folder.isEmpty })?.id ?? spaces.first?.id
        suggest(space?.folder ?? "")
        loading = false
    }

    /// Picks the chosen space's folder, unless the person picked another row. (A typed folder
    /// is its own field, never replaced.)
    private func suggest(_ new: String) {
        if picked.isEmpty || picked == suggestedFolder { picked = new }
        suggestedFolder = new
    }

    private func start() {
        let program = choice.program(command: command)
        // What Start sends, kept: the form may change while the start is under way.
        let (asked, sent, chosenSpace) = (host, folder, space)
        failure = nil
        // The machine as it is at the tap: the list may change before the task runs.
        guard let target else { return show(.noTarget) }
        starting = true
        let presence = presence
        Task {
            defer { starting = false }
            do {
                let row = try await model.start(program, folder: sent, space: chosenSpace, on: target.host, machine: target.machine)
                Self.remember(sent, spaceFolder: chosenSpace?.folder ?? "", home: home, for: asked, in: defaults)
                // Closed meanwhile: it's in the list. Don't close or navigate over what's up now.
                guard presence.shown else { return }
                dismiss()
                model.openRequest = row
            } catch {
                let failed = StartFailure.classify(error, machine: target.name)
                if presence.shown { return show(failed) }
                Diagnostics.note("start failed: \(failed.message)")
                model.startNotice = "New session on \(target.name): \(failed.message)"
            }
        }
    }

    private func show(_ failed: StartFailure) {
        Diagnostics.note("start failed: \(failed.message)")
        failure = failed
        showingFailure = true
    }
}
