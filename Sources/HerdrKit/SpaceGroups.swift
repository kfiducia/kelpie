import Foundation

/// Grouping the list the way the desktop arranges it: by the Herdr space each agent's tab is in
/// (its `herdr.space` label, named from the machine's `herdr-app` layout document).
public enum SpaceGroups {
    /// The label Herdr on the desktop puts on a terminal it shows in a space.
    public static let spaceLabel = "herdr.space"
    /// On a pane borrowed into another machine's space (mixed-machine spaces), `herdr.space` is
    /// empty and this says where it lives: `<core id>/<space>/<tab>`.
    public static let homeLabel = "herdr.home"

    /// The space an agent's tab is in, from its labels: `herdr.space`, else the space part of
    /// `herdr.home`.
    public static func spaceID(_ labels: [String: String]) -> String? {
        if let id = labels[spaceLabel], !id.isEmpty { return id }
        let home = (labels[homeLabel] ?? "").split(separator: "/", omittingEmptySubsequences: false)
        return home.count == 3 && !home[1].isEmpty ? String(home[1]) : nil
    }

    /// One section. `key` stays the same while it's the same space (for the list's identity);
    /// `title` is the space's name, with its machine when names repeat; nil: agents in no space.
    public struct Group<T>: Sendable where T: Sendable {
        public var key: String
        public var title: String?
        public var items: [T]
    }

    /// Groups `items` by space, keeping their order within each. A space is looked up on the
    /// agent's machine; only if that machine doesn't list it, on whichever one other machine does
    /// (a tab in another machine's space). An id that can't be pinned to one machine stays with
    /// the agent's own machine, titled by the id, so two machines' agents are never mixed.
    /// Groups are sorted by title (then key), case-insensitively; the no-space group comes last.
    public static func group<T: Sendable>(_ items: [T], space: (T) -> (machine: String, id: String?),
                                          spaces: [String: [Launch.Space]]) -> [Group<T>] {
        var titleOf: [String: String] = [:]
        var order: [String] = []
        var members: [String: [T]] = [:]
        var none: [T] = []
        func place(_ id: String, on machine: String) -> (machine: String, title: String) {
            if let s = spaces[machine]?.first(where: { $0.id == id }) { return (machine, s.title) }
            let elsewhere = spaces.filter { $0.key != machine }.compactMap { m, list in
                list.first(where: { $0.id == id }).map { (m, $0.title) }
            }
            return elsewhere.count == 1 ? elsewhere[0] : (machine, id)
        }
        for item in items {
            let (machine, id) = space(item)
            guard let id, !id.isEmpty else { none.append(item); continue }
            let found = place(id, on: machine)
            let key = found.machine + "|" + id
            if members[key] == nil {
                order.append(key)
                titleOf[key] = found.title
            }
            members[key, default: []].append(item)
        }
        // The same space name twice: say which machine.
        let names = order.map { titleOf[$0] ?? "" }
        let repeated = Set(names.filter { name in names.filter { $0 == name }.count > 1 })
        var groups = order.map { key -> Group<T> in
            var title = titleOf[key] ?? ""
            if repeated.contains(title) { title += " · " + (key.split(separator: "|").first.map(String.init) ?? "") }
            return Group(key: key, title: title, items: members[key] ?? [])
        }
        groups.sort {
            let order = ($0.title ?? "").localizedCaseInsensitiveCompare($1.title ?? "")
            return order == .orderedSame ? $0.key < $1.key : order == .orderedAscending
        }
        if !none.isEmpty { groups.append(Group(key: "none", title: nil, items: none)) }
        return groups
    }
}
