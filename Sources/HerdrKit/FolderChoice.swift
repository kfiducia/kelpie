import Foundation

/// Where a new session starts, for the New session form: home, the chosen space's folder, a
/// folder the machine's sessions are in or one started in before, or one typed in. The form
/// marks the choice that matches the folder it will send, so it's always clear which one is used.
///
/// `home` is the machine's own home folder as its shell says (`homeProbe`), e.g. `/Users/k` or
/// `C:\Users\k`; empty while it isn't known. With it, `/Users/k` is home like `~`, and
/// `/Users/k/code` the same folder as `~/code`.
public enum FolderChoice {
    // MARK: - The same folder

    /// The same folder however it was typed: no surrounding spaces, no trailing slash, empty for
    /// home (`~`, `~/` and `home` itself), and `~/rest` for a folder in home.
    public static func normalized(_ folder: String, home: String = "") -> String {
        let f = trimmed(folder)
        if f == "~" { return "" }
        if f.hasPrefix("~\\") { return "~/" + f.dropFirst(2) }
        let h = trimmed(home)
        guard !h.isEmpty, h != "~", h != "/" else { return f }
        let options: String.CompareOptions = isWindowsPath(h) ? [.anchored, .caseInsensitive] : [.anchored]
        if f.count == h.count, f.range(of: h, options: options) != nil { return "" }
        for separator in ["/", "\\"] {
            if let r = f.range(of: h + separator, options: options) {
                return "~/" + f[r.upperBound...]
            }
        }
        return f
    }

    public static func same(_ a: String, _ b: String, home: String = "") -> Bool {
        normalized(a, home: home) == normalized(b, home: home)
    }

    /// Whether `folder` is home.
    public static func isHome(_ folder: String, home: String = "") -> Bool {
        normalized(folder, home: home).isEmpty
    }

    // MARK: - Showing a folder

    /// What the form says it starts in: home for an empty folder, a folder in home as `~/…`.
    public static func describe(_ folder: String, home: String = "") -> String {
        let f = normalized(folder, home: home)
        return f.isEmpty ? "the home folder" : f
    }

    /// The full path for a row's second line: `~` for home, `~/code` for a folder in it.
    public static func abbreviated(_ folder: String, home: String = "") -> String {
        let f = normalized(folder, home: home)
        return f.isEmpty ? "~" : f
    }

    /// A row's name for a folder: its last part (`/` or `\` separated), "Home" for home.
    public static func title(_ folder: String, home: String = "") -> String {
        if isHome(folder, home: home) { return "Home" }
        let f = trimmed(folder)
        let last = f.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        return last.isEmpty ? f : last
    }

    /// An example for the empty "Other folder" field, in the machine's own kind of path.
    public static func example(home: String = "") -> String {
        let h = trimmed(home)
        return isWindowsPath(h) ? h + "\\code" : "~/code/project"
    }

    // MARK: - Folders to offer

    /// The folders a machine's terminals are in, live ones first, then the most recent (by
    /// when their status last changed, then the newest terminal). `machine` picks one reached
    /// through the connected core (its `machine/tN` terminals); nil, the core's own.
    /// A missing folder (reported as `/`) isn't one.
    public static func machineFolders(_ terminals: [Terminal], on machine: String? = nil) -> [String] {
        terminals
            .filter { $0.machine == machine }
            .sorted { a, b in
                let la = a.state == "live", lb = b.state == "live"
                if la != lb { return la }
                let ma = a.statusMs ?? 0, mb = b.statusMs ?? 0
                if ma != mb { return ma > mb }
                return number(a.address) > number(b.address)
            }
            .map(\.cwd)
            .filter { !trimmed($0).isEmpty && trimmed($0) != "/" }
    }

    /// Folders to offer below Home and the space's folder: the machine's (`machineFolders`)
    /// first, then the ones typed here before, newest first; none that is home or the space's
    /// own folder (those have their rows), no repeats, at most `limit`. The newest `typedShare`
    /// typed folders always have a place, however many folders the machine's terminals are
    /// in, so a folder typed here never drops out of the list.
    public static func offered(_ machine: [String] = [], typed: [String], spaceFolder: String,
                               home: String = "", limit: Int = 8, typedShare: Int = 3) -> [String] {
        let excluded: Set<String> = ["", normalized(spaceFolder, home: home)]
        func distinct(_ folders: [String], skipping: Set<String>) -> [(key: String, folder: String)] {
            var seen = skipping
            return folders.compactMap { f in
                let key = normalized(f, home: home)
                return seen.insert(key).inserted ? (key, trimmed(f)) : nil
            }
        }
        let typedAll = distinct(typed, skipping: excluded)
        let reserved = Set(typedAll.prefix(max(0, min(typedShare, limit))).map(\.key))
        let machineAll = distinct(machine, skipping: excluded)
        // The machine's fill what the reserved typed ones leave. A reserved one the machine's
        // terminals are in too keeps its place among the machine's when it fits there, which
        // frees a place: grow the machine's share until it stops changing.
        var room = max(0, limit - reserved.count)
        while true {
            let covered = machineAll.prefix(room).filter { reserved.contains($0.key) }.count
            let next = min(limit, max(0, limit - reserved.count + covered))
            if next <= room { break }
            room = next
        }
        let machinePart = machineAll.prefix(room)
        let shown = Set(machinePart.map(\.key))
        let typedPart = typedAll.filter { !shown.contains($0.key) }
        // Reserved ones are typedPart's first, so cutting at `limit` only drops unreserved ones.
        return Array((machinePart + typedPart).prefix(limit).map(\.folder))
    }

    /// The typed list after a start in `folder`: it goes first, an earlier copy is dropped, at
    /// most `limit` kept. A start in the space's own folder or home isn't a custom folder:
    /// the list stays as it was.
    public static func remembering(_ folder: String, in recents: [String], spaceFolder: String,
                                   home: String = "", limit: Int = 8) -> [String] {
        let f = normalized(folder, home: home)
        guard !f.isEmpty, f != normalized(spaceFolder, home: home) else { return recents }
        return Array(([trimmed(folder)] + recents.filter { normalized($0, home: home) != f }).prefix(limit))
    }

    // MARK: - Learning home

    /// The `machine.exec` line that prints the machine's home folder: sh's `$HOME`, or on
    /// Windows (where the core runs it with cmd.exe) the user profile.
    public static func homeProbe(_ platform: Launch.Platform) -> String {
        switch platform {
        case .unix: "printf %s \"$HOME\""
        case .windows: "echo %USERPROFILE%"
        }
    }

    /// The home folder from what `homeProbe` printed; nil unless it's an absolute path (an
    /// unset variable comes back empty, or as cmd's `%USERPROFILE%`).
    public static func home(probeOutput: String) -> String? {
        let h = trimmed(probeOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !h.contains("\n"), !h.contains("%"), h != "/" else { return nil }
        return h.hasPrefix("/") || isWindowsPath(h) ? h : nil
    }

    // MARK: - Helpers

    /// No surrounding spaces, no trailing separator, except a root's own: `/`, or `C:\`
    /// (`C:` alone is the drive's current folder).
    static func trimmed(_ folder: String) -> String {
        var f = folder.trimmingCharacters(in: .whitespaces)
        while f.count > 1, f.hasSuffix("/") || f.hasSuffix("\\"), !(f.count == 3 && f.dropFirst().hasPrefix(":")) {
            f.removeLast()
        }
        return f
    }

    /// `C:\…`, `C:/…` or a `\\server\share` path.
    static func isWindowsPath(_ path: String) -> Bool {
        let chars = Array(path)
        if path.hasPrefix("\\\\") { return true }
        return chars.count >= 3 && chars[0].isLetter && chars[1] == ":" && (chars[2] == "\\" || chars[2] == "/")
    }

    /// The `N` of `tN` (or `machine/tN`), for telling newer terminals apart.
    static func number(_ address: String) -> Int {
        let last = address.split(separator: "/").last ?? ""
        return Int(last.drop(while: { !$0.isNumber })) ?? 0
    }
}
