/// The rules for typing into a terminal with a phone's keyboard. The keyboard only knows what was
/// typed into it, while the program on the other end can rewrite the line at any time (a shell
/// completion, history, a redraw).
public enum TerminalTyping {
    /// Whether these bytes may make the program rewrite the line: Tab, Enter, Esc, arrows, Ctrl
    /// keys. Not DEL: a correction is itself backspaces, mid-way through the keyboard's own edit.
    public static func rewritesLine(_ bytes: some Sequence<UInt8>) -> Bool {
        bytes.contains { $0 < 0x20 }
    }

    /// What the keyboard may do to the text.
    public struct Traits: Equatable, Sendable {
        public let autocorrect: Bool
        public let spellCheck: Bool
        public let inlinePrediction: Bool
        public let mathCompletion: Bool
    }

    /// The terminal to judge by, straight from its machine's board: the list leaves out one
    /// that never reported itself (`items`), and an agent started by hand may never. nil when the
    /// machine is offline, as what was last seen there may be gone.
    public static func terminal(_ address: String, on board: AttentionBoard?, offline: Bool) -> Terminal? {
        offline ? nil : board?.terminals[address]
    }

    /// Autocorrect and spell check follow the person's choice only while an agent is in front,
    /// where they type words. At a shell, in any other program, or when nothing says what runs
    /// there, they are off: those want commands exactly as typed. Inline predictions and math
    /// results are always off: the terminal view doesn't draw them, so they would be text nobody
    /// saw.
    public static func traits(autocorrect: Bool, terminal: Terminal?) -> Traits {
        let on = autocorrect && terminal.map(Programs.agentInFront) == true
        return Traits(autocorrect: on, spellCheck: on, inlinePrediction: false, mathCompletion: false)
    }

    public enum Step: Equatable, Sendable {
        /// Send what the keyboard is still composing (marked text), as typed.
        case commitComposition
        /// Drop what the keyboard is still composing, sending none of it.
        case discardComposition
        /// Send the key.
        case send
        /// Make the keyboard forget what it thinks is on the line.
        case forgetTyped
    }

    /// What a key sent from outside the keyboard (the bar, the strip) does, in order. A key that
    /// rewrites the line goes after anything still composing, or that text would be lost, or land
    /// after what the program wrote. Except Escape, which cancels a composition, as on a hardware
    /// keyboard. (An arrow also starts with the Esc byte, but is more than that byte.)
    public static func steps(for bytes: some Sequence<UInt8>, composing: Bool) -> [Step] {
        guard rewritesLine(bytes) else { return [.send] }
        let composition: Step = bytes.elementsEqual([0x1b]) ? .discardComposition : .commitComposition
        return (composing ? [composition] : []) + [.send, .forgetTyped]
    }
}
