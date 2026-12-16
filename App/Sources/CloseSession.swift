import HerdrKit
import SwiftUI

/// Asks before closing a session: it ends the program running there, sub-agents and all, the
/// same as closing its tab on the desktop. `closing` is the row asked about; `closed` runs when
/// it ended (a terminal screen goes back).
struct CloseSessionDialog: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var closing: Row?
    var closed: () -> Void = {}
    /// A close on its way: another tap doesn't send a second kill.
    @State private var inFlight: Set<String> = []

    func body(content: Content) -> some View {
        content.confirmationDialog(
            closing.map { "Close \($0.item.terminal.displayName)?" } ?? "",
            isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }),
            titleVisibility: .visible,
            presenting: closing
        ) { row in
            Button("Close session", role: .destructive) {
                guard inFlight.insert(row.id).inserted else { return }
                Task {
                    let ended = await model.close(row)
                    inFlight.remove(row.id)
                    if ended { closed() }
                }
            }
        } message: { row in
            Text("Ends what's running in it on \(machine(row)), like closing its tab in Herdr on the desktop. Anything it hasn't saved is lost.")
        }
    }

    private func machine(_ row: Row) -> String {
        row.item.terminal.machine ?? row.machine.components(separatedBy: ".").first ?? row.machine
    }
}

extension View {
    func closeSessionDialog(_ closing: Binding<Row?>, closed: @escaping () -> Void = {}) -> some View {
        modifier(CloseSessionDialog(closing: closing, closed: closed))
    }
}
