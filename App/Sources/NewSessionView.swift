import HerdrKit
import SwiftUI

/// Starts a new session (Claude Code, Codex, a shell or a command) on a machine. Put in one of
/// the desktop's spaces, Herdr on that Mac opens it as a new tab there too.
struct NewSessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private enum Kind: String, CaseIterable, Identifiable {
        case claude = "Claude", codex = "Codex", shell = "Shell", custom = "Command"
        var id: String { rawValue }
    }

    /// The chosen target's id (`StartTarget.id`): a connected machine, or one reached through it.
    @State private var host: String = ""
    @State private var spaces: [Launch.Space] = []
    @State private var spaceID: String?
    @State private var kind: Kind = .claude
    @State private var command = ""
    @State private var folder = ""
    /// The folder last filled in from a space: a folder the person typed isn't replaced.
    @State private var suggestedFolder = ""
    /// Folders this machine's sessions were started in before (not a space's own), newest first.
    @State private var recents: [String] = []
    @State private var loading = false
    @State private var starting = false
    @State private var problem: String?
    /// A start went unanswered and may still be running: no second Start from here, so it can't
    /// be started twice without looking at the list first.
    @State private var mayHaveStarted = false

    /// Connected machines first, then the machines they reach ("sixteen (via studio)").
    private var targets: [StartTarget] { model.startTargets }
    private var target: StartTarget? { targets.first { $0.id == host } }
    private var space: Launch.Space? { spaces.first { $0.id == spaceID } }

    var body: some View {
        Form {
            if targets.count > 1 {
                Picker("Machine", selection: $host) {
                    ForEach(targets) { Text($0.title).tag($0.id) }
                }
            }
            Section {
                Picker("Run", selection: $kind) {
                    ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if kind == .custom {
                    TextField("Command", text: $command)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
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
            if let problem {
                Section {
                    Text(problem).foregroundStyle(.red)
                    if mayHaveStarted {
                        Button("Back to the list") { dismiss() }
                    }
                }
            }
        }
        .navigationTitle("New session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                if starting { ProgressView() } else {
                    Button("Start", action: start)
                        .disabled(mayHaveStarted || host.isEmpty || loading || (kind == .custom && command.trimmingCharacters(in: .whitespaces).isEmpty))
                }
            }
        }
        .onAppear { if host.isEmpty { host = targets.first?.id ?? "" } }
        // The chosen machine went away (its link dropped, or it was added directly meanwhile):
        // pick what's there rather than leave Start doing nothing.
        .onChange(of: targets.map(\.id)) { _, ids in
            if !ids.contains(host) { host = ids.first ?? "" }
        }
        .task(id: host) { await load() }
        .task(id: host) { recents = Self.recents(for: host) }
        // Learn early whether it's Windows (PowerShell, not sh), so Start doesn't wait on it.
        .task(id: host) { if let target { _ = try? await model.platform(of: target.host, machine: target.machine) } }
        .onChange(of: spaceID) { _, _ in suggest(space?.folder ?? "") }
    }

    private var name: String { target?.name ?? "" }

    // MARK: - Folder

    /// The space's folder (home without one), recent folders, and a field for any other. The
    /// checkmark is on the row matching the folder Start sends, the field's when none does, and
    /// the footer says where it starts, so a typed folder never looks unused.
    private var folderSection: some View {
        let spaceFolder = space?.folder ?? ""
        let offered = FolderChoice.offered(recents, spaceFolder: spaceFolder)
        let hasSpaceFolder = !FolderChoice.normalized(spaceFolder).isEmpty
        let onARow = FolderChoice.same(folder, spaceFolder) || FolderChoice.same(folder, "")
            || offered.contains { FolderChoice.same(folder, $0) }
        return Section {
            if hasSpaceFolder, let space {
                folderRow("\(space.title)'s folder", path: spaceFolder, sets: spaceFolder, id: "folder-space")
            }
            // `~`, not empty: an empty folder is one a space may still fill in.
            folderRow("Home", path: "~", sets: "~", id: "folder-home")
            ForEach(offered, id: \.self) { recent in
                folderRow((recent as NSString).lastPathComponent, path: recent, sets: recent,
                          id: "folder-recent")
            }
            HStack {
                TextField("Another folder", text: $folder)
                    .font(.callout.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("folder-field")
                if !onARow { checkmark }
            }
            .accessibilityAddTraits(onARow ? [] : .isSelected)
        } header: {
            Text("Folder")
        } footer: {
            if !name.isEmpty {
                Text("Starts in \(Text(FolderChoice.describe(folder)).font(.footnote.monospaced()).bold()) on \(name).")
                    .accessibilityIdentifier("folder-destination")
            }
        }
    }

    private func folderRow(_ title: String, path: String, sets value: String, id: String) -> some View {
        let chosen = FolderChoice.same(folder, value)
        return Button {
            folder = value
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

    private static func recents(for host: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: recentsKey(host)) ?? []
    }

    private static func remember(_ folder: String, spaceFolder: String, for host: String) {
        let updated = FolderChoice.remembering(folder, in: recents(for: host), spaceFolder: spaceFolder)
        UserDefaults.standard.set(updated, forKey: recentsKey(host))
    }

    private func load() async {
        let asked = host
        guard let target else { return }
        // Folders belong to a machine: nothing picked on the last one carries over.
        spaces = []
        spaceID = nil
        folder = ""
        suggestedFolder = ""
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

    /// Fills the folder from the chosen space, unless the person typed their own.
    private func suggest(_ new: String) {
        if folder.isEmpty || folder == suggestedFolder { folder = new }
        suggestedFolder = new
    }

    private func start() {
        let program: Launch.Program = switch kind {
        case .claude: .claude
        case .codex: .codex
        case .shell: .shell
        case .custom: .command(command.trimmingCharacters(in: .whitespaces))
        }
        // What Start sends, kept: the form may change while the start is under way.
        let (asked, sent, chosenSpace) = (host, folder, space)
        starting = true
        problem = nil
        Task {
            defer { starting = false }
            do {
                guard let target else { return }
                let row = try await model.start(program, folder: sent, space: chosenSpace, on: target.host, machine: target.machine)
                Self.remember(sent, spaceFolder: chosenSpace?.folder ?? "", for: asked)
                dismiss()
                model.openRequest = row
            } catch RPCError.server(_, let message, _) {
                problem = message
            } catch let error as AppModel.StartError {
                mayHaveStarted = true
                problem = error.localizedDescription
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
