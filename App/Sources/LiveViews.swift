import HerdrKit
import SwiftUI

/// Locked / Live / Reconnecting… / Offline · 2m ago: unlocked and connected to what's online,
/// or not. Each machine's own state is in the machines menu. Tap to unlock or reconnect.
struct ConnectionBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            Task { await model.retryNow() }
        } label: {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(text).font(.caption.weight(.medium)).monospacedDigit()
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color(.tertiarySystemFill), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("connection-badge")
    }

    private var text: String {
        // Face ID was cancelled: one tap asks again.
        if model.locked { return "Locked · tap to unlock" }
        return switch model.freshness {
        case .live: "Live"
        case .reconnecting: "Reconnecting…"
        case .offline(let since):
            since.map { "Offline · \(Age.short(model.now.timeIntervalSince($0))) ago" } ?? "Offline"
        }
    }

    private var color: Color {
        if model.locked { return .yellow }
        return switch model.freshness {
        case .live: .green
        case .reconnecting: .orange
        case .offline: .gray
        }
    }
}

/// One machine's connection, for the machines menu: live, away (asleep or unreachable, retried
/// on its own), can't connect (needs fixing), connecting or offline, and why.
struct MachineStatus {
    var label: String
    var symbol: String
    var detail: String?

    @MainActor init(_ host: String, in model: AppModel) {
        let why = model.failures[host]
        let heard = model.lastHeard[host].map { "Last heard \(Age.short(model.now.timeIntervalSince($0))) ago." }
        let state: (String, String, String?) =
            if model.links[host] == .live { ("Live", "checkmark.circle.fill", nil) }
            else if model.needsYou.contains(host) { ("Can't connect", "exclamationmark.triangle.fill", why) }
            else if let why { ("Away", "moon.zzz", [why, heard].compactMap { $0 }.joined(separator: " ")) }
            else if model.links[host] == .connecting { ("Connecting…", "arrow.triangle.2.circlepath", nil) }
            else { ("Offline", "circle", heard) }
        (label, symbol, detail) = state
    }
}

enum Age {
    /// 40s, 4m, 2h, 3d.
    static func short(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        return "\(s / 86400)d"
    }

    /// How long an agent has been in its state, from the core's `status_ms`.
    static func of(_ terminal: Terminal, now: Date) -> String? {
        guard let ms = terminal.statusMs, ms > 0 else { return nil }
        return short(now.timeIntervalSince(Date(timeIntervalSince1970: Double(ms) / 1000)))
    }
}

/// A compact answer button, the same shape as the terminal's key strip.
struct AnswerCap: View {
    let title: String
    let systemImage: String
    var tint: Color = .accentColor
    var filled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage).font(.system(size: 12, weight: .bold))
                Text(title).font(.system(size: 14, weight: .semibold))
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .foregroundStyle(filled ? Color.white : tint)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(filled ? tint : Color(.tertiarySystemFill))
            )
            .contentShape(Rectangle())
        }
        // Plain: in a List row, every other button style fires all the row's buttons at once.
        .buttonStyle(.plain)
    }
}

/// A permission prompt's own words off the screen, scrolling when long.
struct PromptDetail: View {
    let text: String

    var body: some View {
        ScrollView {
            Text(text)
                .font(TerminalFont.font(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxHeight: 100)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What became of an answer, where its buttons were.
struct AnswerStateLabel: View {
    let state: AnswerState

    var body: some View {
        Label(state.label, systemImage: state == .checking ? "clock" : "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(state == .checking ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A question's options as buttons, the way the desk's board shows them: side by side when
/// they fit, else one per line. The Recommended one is filled.
struct MenuButtons: View {
    let menu: Choices
    let choose: (Choices.Option) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons }
            VStack(alignment: .leading, spacing: 6) { buttons }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        ForEach(menu.options, id: \.n) { option in
            Button { choose(option) } label: {
                Text(option.label)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(minHeight: 30)
                    .foregroundStyle(option.recommended ? Color.white : Color.accentColor)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(option.recommended ? Color.accentColor : Color(.tertiarySystemFill))
                    )
                    .contentShape(Rectangle())
            }
            // Plain: in a List row, every other button style fires all the row's buttons at once.
            .buttonStyle(.plain)
            .accessibilityIdentifier("menu-option-\(option.n)")
        }
    }
}

/// The machines a connected core knows. Adding one puts this phone's restricted key on it
/// through that core, then connects to it directly.
struct DiscoverView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let via: String
    /// Off when pushed inside another sheet (Add a machine): its back button is the way out there.
    var showsDone = true
    /// Add all, running; stopped if the screen goes away (closing it means stop).
    @State private var adding: Task<Void, Never>?
    @State private var found: [AppModel.Discovered] = []
    @State private var addresses: [String: String] = [:]
    @State private var busy: String?
    @State private var problem: String?
    @State private var loading = true

    var body: some View {
        List {
            Section {
                if loading {
                    ProgressView()
                } else if found.isEmpty {
                    Text("\(via) doesn't know any other machines.").foregroundStyle(.secondary)
                }
                ForEach(found) { machine in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(machine.name).font(.headline)
                            Spacer()
                            if machine.added {
                                Label("Added", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
                            } else if busy == machine.name {
                                ProgressView()
                            } else {
                                AnswerCap(title: "Add", systemImage: "plus", filled: true) { add(machine) }
                                    .disabled(busy != nil)
                            }
                        }
                        if !machine.added {
                            TextField("Address", text: binding(machine))
                                .font(.caption.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                        }
                    }
                }
            } footer: {
                Text("Adding puts this phone's key on that machine through \(via), limited to Herdr (`hc connect`) like the key you added by hand. Nothing else in its authorized_keys changes.")
            }
            if found.filter({ !$0.added }).count > 1 {
                Section {
                    Button {
                        addAll()
                    } label: {
                        Label("Add all \(found.filter { !$0.added }.count)", systemImage: "plus.circle.fill")
                    }
                    .disabled(busy != nil)
                    .accessibilityIdentifier("discover-add-all")
                }
            }
            if let problem {
                Section { Text(problem).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Machines \(Discovery.shortName(via)) knows")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDone { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onDisappear { adding?.cancel() }
        .task { await load() }
    }

    private func binding(_ machine: AppModel.Discovered) -> Binding<String> {
        Binding(get: { addresses[machine.name] ?? machine.address }, set: { addresses[machine.name] = $0 })
    }

    private func load() async {
        defer { loading = false }
        do {
            found = try await model.discover(via: via)
        } catch {
            problem = "Couldn't ask \(via): \(error.localizedDescription)"
        }
    }

    /// One after another, each at the address its field shows; stops at the first that fails
    /// (its problem shows), so a wrong suffix doesn't fail them all.
    private func addAll() {
        // Set before the task runs, so a second tap can't start a second round.
        guard busy == nil else { return }
        problem = nil
        let todo = found.filter { !$0.added }
        busy = todo.first?.name
        adding = Task {
            defer { adding = nil }
            for (n, machine) in todo.enumerated() {
                guard !Task.isCancelled else { break }
                busy = machine.name
                let address = (addresses[machine.name] ?? machine.address).trimmingCharacters(in: .whitespaces)
                do {
                    try await model.addDiscovered(machine.name, address: address, via: via)
                    if let i = found.firstIndex(where: { $0.name == machine.name }) { found[i].added = true }
                } catch {
                    let why = if case RPCError.server(_, let message, _) = error { message } else { error.localizedDescription }
                    let rest = todo.count - n - 1
                    problem = "\(machine.name): \(why)" + (rest > 0 ? " (\(rest) more not added)" : "")
                    break
                }
            }
            busy = nil
        }
    }

    private func add(_ machine: AppModel.Discovered) {
        busy = machine.name
        problem = nil
        let address = (addresses[machine.name] ?? machine.address).trimmingCharacters(in: .whitespaces)
        Task {
            defer { busy = nil }
            do {
                try await model.addDiscovered(machine.name, address: address, via: via)
                if let i = found.firstIndex(of: machine) { found[i].added = true }
            } catch RPCError.server(_, let message, _) {
                problem = message
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
