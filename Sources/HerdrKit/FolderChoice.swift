import Foundation

/// Where a new session starts, for the New session form: the chosen space's folder, a folder
/// started in before, or one typed in. The form marks the choice that matches the folder it
/// will send, so it's always clear which one is used.
public enum FolderChoice {
    /// The same folder however it was typed: no surrounding spaces, no trailing slash, and
    /// empty for home (`~` and `~/` too).
    public static func normalized(_ folder: String) -> String {
        var f = folder.trimmingCharacters(in: .whitespaces)
        // Not a root's own separator: `/`, or `C:\` (`C:` alone is the drive's current folder).
        while f.count > 1, f.hasSuffix("/") || f.hasSuffix("\\"), !(f.count == 3 && f.dropFirst().hasPrefix(":")) {
            f.removeLast()
        }
        return f == "~" ? "" : f
    }

    public static func same(_ a: String, _ b: String) -> Bool { normalized(a) == normalized(b) }

    /// What the form says it starts in: home for an empty folder.
    public static func describe(_ folder: String) -> String {
        let f = normalized(folder)
        return f.isEmpty ? "the home folder" : f
    }

    /// Recent folders to offer, newest first: none that is the space's own folder (that has its
    /// row already), no repeats.
    public static func offered(_ recents: [String], spaceFolder: String) -> [String] {
        var seen: Set<String> = [normalized(spaceFolder)]
        return recents.filter { seen.insert(normalized($0)).inserted }
    }

    /// The recent list after a start in `folder`: it goes first, an earlier copy is dropped, at
    /// most `limit` kept. A start in the space's own folder or home isn't a custom folder:
    /// the list stays as it was.
    public static func remembering(_ folder: String, in recents: [String], spaceFolder: String,
                                   limit: Int = 5) -> [String] {
        let f = normalized(folder)
        guard !f.isEmpty, f != normalized(spaceFolder) else { return recents }
        return Array(([f] + recents.filter { normalized($0) != f }).prefix(limit))
    }
}
