import Foundation

/// What a program may put on the phone's clipboard with OSC 52 (Claude Code's `/copy`, tmux,
/// vim's `"+y` over SSH). Only writes: a remote program never gets to read the clipboard.
public enum ClipboardWrite {
    /// The most a program may copy at once. The terminal parser accepts OSC strings of tens of
    /// megabytes; text worth pasting is far smaller, and a runaway program shouldn't fill memory.
    public static let maximumBytes = 1_048_576

    /// The text to put on the clipboard, or nil to ignore the copy: empty, over the size cap,
    /// or not UTF-8 (a stray binary blob is not something anyone meant to paste).
    public static func text(from content: Data, maximumBytes: Int = maximumBytes) -> String? {
        guard !content.isEmpty, content.count <= maximumBytes else { return nil }
        return String(data: content, encoding: .utf8)
    }
}
