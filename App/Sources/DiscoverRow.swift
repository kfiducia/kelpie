import HerdrKit
import SwiftUI

/// At the top of the list: machines a connected one knows that aren't on this phone yet, so one
/// machine set up by hand is enough. "Not now" hides it until that set of machines changes.
struct DiscoverRow: View {
    @Environment(AppModel.self) private var model
    @Binding var discoveringVia: String?
    /// Machines put aside with Not now, comma-separated: the offer comes back only for a new one.
    @AppStorage("discover.dismissed") private var dismissed = ""

    var body: some View {
        // The first machine with something new to offer; its own names only, so the words match
        // what Add opens.
        let put = Set(dismissed.split(separator: ",").map(String.init))
        if let first = model.discoverable.first(where: { !Set($0.names).isSubset(of: put) }) {
            let all = first.names
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text("\(Discovery.shortName(first.via)) knows \(words(all)) — not on this phone yet.")
                        .font(.subheadline)
                } icon: {
                    Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(Color.accentColor)
                }
                HStack(spacing: 8) {
                    AnswerCap(title: all.count == 1 ? "Add it" : "Add them", systemImage: "plus", filled: true) {
                        discoveringVia = first.via
                    }
                    AnswerCap(title: "Not now", systemImage: "xmark") {
                        dismissed = put.union(all).sorted().joined(separator: ",")
                    }
                    Spacer()
                }
            }
            .padding(.vertical, 4)
            .accessibilityIdentifier("discover-offer")
        }
    }

    private func words(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        case 2, 3: names.dropLast().joined(separator: ", ") + " and " + names.last!
        default: names.prefix(2).joined(separator: ", ") + " and \(names.count - 2) more"
        }
    }
}
