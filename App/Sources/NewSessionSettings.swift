import HerdrKit
import SwiftUI

/// What New session offers, kept on this phone: which agents (and Shell) show, in what order,
/// and which one is picked when it opens. Command is always offered, last.
enum NewSessionSettings {
    /// The person's list of choice ids (`NewSessionMenu.Choice.id`), the ones shown, in order;
    /// absent until they change what's shown or its order.
    static let chosenKey = "newSession.programs"
    /// Every row of the settings list in the order it was left (shown and hidden): only the
    /// settings screen's order, so moving hidden rows changes nothing New session offers.
    static let orderKey = "newSession.order"
    /// The choice picked when the sheet opens; absent: the first offered.
    static let defaultKey = "newSession.default"

    /// Read from the model's own store (`AppModel.defaults`), so the demo's choices stay in its throwaway one.
    static func chosen(in defaults: UserDefaults) -> [String]? { defaults.stringArray(forKey: chosenKey) }
    static func order(in defaults: UserDefaults) -> [String]? { defaults.stringArray(forKey: orderKey) }
    static func preferred(in defaults: UserDefaults) -> String? { defaults.string(forKey: defaultKey) }
}

/// The settings for New session: toggle and drag the programs it offers, and pick the default.
struct NewSessionSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    private let defaults: UserDefaults

    private struct Item: Identifiable, Equatable {
        var choice: NewSessionMenu.Choice
        var shown: Bool
        var id: String { choice.id }
    }

    @State private var items: [Item]
    @State private var preferred: String
    /// Still the built-in list: nothing saved until the person changes what's shown or its order.
    @State private var customised: Bool
    /// The rows were just reloaded by "Back to the built-in list": not the person's change.
    @State private var reloaded = false

    init(defaults: UserDefaults) {
        self.defaults = defaults
        _items = State(initialValue: Self.load(defaults))
        _preferred = State(initialValue: NewSessionSettings.preferred(in: defaults) ?? "")
        _customised = State(initialValue: NewSessionSettings.chosen(in: defaults) != nil)
    }

    var body: some View {
        Form {
            // Above the list, which is long: every agent the table can start.
            Section {
                Picker("Start with", selection: $preferred) {
                    Text("First in the list").tag("")
                    ForEach(items.filter(\.shown)) { Text($0.choice.name).tag($0.id) }
                    Text("Command").tag(NewSessionMenu.Choice.command.id)
                }
            }
            Section {
                ForEach($items) { $item in
                    Toggle(isOn: $item.shown) {
                        HStack(spacing: 10) {
                            ProgramTile(program: item.choice.entry)
                            Text(item.choice.name)
                        }
                    }
                    .accessibilityIdentifier("offer-\(item.id)")
                }
                .onMove { from, to in items.move(fromOffsets: from, toOffset: to) }
            } header: {
                Text("Offer")
            } footer: {
                Text(customised
                     ? "Drag to change the order. An agent a Mac doesn't seem to have is dimmed, and Start still tries it. Command is always offered, last."
                     : "Until you change what's shown, New session offers these plus any other agent each Mac has (asked of its login shell). Command is always offered, last.")
            }
            if customised {
                Section {
                    Button("Back to the built-in list") {
                        defaults.removeObject(forKey: NewSessionSettings.chosenKey)
                        defaults.removeObject(forKey: NewSessionSettings.orderKey)
                        customised = false
                        let fresh = Self.load(defaults)
                        reloaded = fresh != items  // onChange only runs on a change
                        items = fresh
                        forgetHiddenDefault()
                    }
                }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("New session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        .onAppear { forgetHiddenDefault() }
        .onChange(of: items) { old, new in
            defer { forgetHiddenDefault() }
            // Reloading the built-in list isn't a choice.
            if reloaded { reloaded = false; return }
            defaults.set(new.map(\.id), forKey: NewSessionSettings.orderKey)
            // Only what's shown, or its order, makes the list the person's own.
            if customised || NewSessionMenu.customises(from: old.map { ($0.id, $0.shown) }, to: new.map { ($0.id, $0.shown) }) {
                customised = true
                defaults.set(new.filter(\.shown).map(\.id), forKey: NewSessionSettings.chosenKey)
            }
        }
        .onChange(of: preferred) { _, id in
            if id.isEmpty { defaults.removeObject(forKey: NewSessionSettings.defaultKey) }
            else { defaults.set(id, forKey: NewSessionSettings.defaultKey) }
        }
    }

    /// A "Start with" that's no longer shown goes back to the first in the list, here and in
    /// what's stored, so the picker isn't blank and the old default doesn't return on its own.
    private func forgetHiddenDefault() {
        let kept = NewSessionMenu.validPreferred(preferred, shown: items.filter(\.shown).map(\.id))
        guard kept != preferred else { return }
        preferred = kept
        defaults.removeObject(forKey: NewSessionSettings.defaultKey)
    }

    private static func load(_ defaults: UserDefaults) -> [Item] {
        NewSessionMenu.arranged(chosen: NewSessionSettings.chosen(in: defaults), order: NewSessionSettings.order(in: defaults))
            .map { Item(choice: $0.choice, shown: $0.shown) }
    }
}
