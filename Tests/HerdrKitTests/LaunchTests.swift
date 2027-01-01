import Foundation
import Testing
@testable import HerdrKit

@Suite struct LaunchTests {
    @Test func readsTheDesktopSpaces() throws {
        let json = #"{"value":{"spaces":[{"id":"sp1","name":"","folder":"/Users/k/github/herdr-mobile","tabs":[{"id":"a"},{"id":"b"}]},{"id":"sp2","name":"kfiducia","folder":"/Users/k","tabs":[]},{"id":"","name":"bad"}]}}"#
        let doc = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        let spaces = Launch.spaces(doc)
        #expect(spaces.map(\.id) == ["sp1", "sp2"])
        #expect(spaces[0].title == "herdr-mobile")
        #expect(spaces[0].tabs == 2)
        #expect(spaces[1].title == "kfiducia")
        #expect(Launch.spaces(.null).isEmpty)
    }

    @Test func aSessionInASpaceIsLabelledForTheDesktop() {
        let space = Launch.Space(id: "sp1", name: "", folder: "/Users/k/x", tabs: 1)
        let p = Launch.runParams(.claude, folder: " /Users/k/x ", space: space)
        #expect(p["line"] == .string(#"s="${SHELL:-/bin/sh}"; exec "$s" -lic 'claude; exec "$0" -li' "$s""#))
        #expect(p["cwd"] == .string("/Users/k/x"))
        #expect(p["labels"]?["herdr.space"] == .string("sp1"))
        #expect(p["labels"]?["herdr.tab"] == nil, "no tab: the desktop makes a new one")
        #expect(p["no_parent"] == .bool(true))
    }

    @Test func anEmptyOrHomeRelativeFolderStartsFromHome() {
        let empty = Launch.runParams(.shell, folder: "", space: nil)
        #expect(empty["line"] == .string(#"cd "$HOME" && s="${SHELL:-/bin/sh}"; exec "$s" -li"#))
        #expect(empty["cwd"] == nil)
        #expect(empty["labels"] == nil)
        let tilde = Launch.runParams(.codex, folder: "~/my code", space: nil)
        #expect(tilde["cwd"] == nil)
        #expect(tilde["line"]?.string?.hasPrefix(#"cd "$HOME"'/my code' && "#) == true)
    }

    @Test func aDriveLetterPathMeansWindows() {
        #expect(Launch.isWindowsPath(#"C:\Users\k"#))
        #expect(Launch.isWindowsPath(" d:/code"))
        for path in ["", "~", "/Users/k", "c:", "~\\code", "a/b:c"] { #expect(!Launch.isWindowsPath(path)) }
    }

    @Test func aShellInASpaceStartsInItsFolder() {
        let space = Launch.Space(id: "s1", name: "github", folder: "/Users/k/github", tabs: 1)
        let p = Launch.runParams(.shell, folder: "/Users/k/github", space: space)
        #expect(p["line"] == .string(Launch.line(.shell, folder: "/Users/k/github")))
        #expect(p["cwd"] == .string("/Users/k/github"))
        #expect(p["labels"]?["herdr.space"] == .string("s1"))
    }

    @Test func aStartIsTaggedSoItCanBeFoundLater() throws {
        let space = Launch.Space(id: "sp1", name: "", folder: "/x", tabs: 0)
        let tagged = Launch.runParams(.claude, folder: "/x", space: space, launch: "L1")
        #expect(tagged["labels"]?["herdr.space"] == .string("sp1"), "the space labels stay")
        #expect(tagged["labels"]?["herdr.seen"] == .string("0"))
        #expect(tagged["labels"]?[Launch.launchLabel] == .string("L1"))
        let alone = Launch.runParams(.shell, folder: "", space: nil, launch: "L2")
        #expect(alone["labels"] == .object([Launch.launchLabel: .string("L2")]))

        let others = [
            Terminal(address: "t1", labels: [Launch.launchLabel: "L0"]),
            Terminal(address: "t2"),
        ]
        #expect(Launch.started("L1", in: others) == nil, "another start's terminal isn't this one")
        let gone = Terminal(address: "t3", state: "finished", labels: [Launch.launchLabel: "L1"])
        let live = Terminal(address: "t4", labels: [Launch.launchLabel: "L1"])
        #expect(Launch.started("L1", in: others + [gone])?.address == "t3")
        #expect(Launch.started("L1", in: others + [gone, live])?.address == "t4", "a live one first")

        let json = #"{"terminals":[{"address":"t9","cwd":"/x","state":"live","turn":0,"labels":{"herdr.launch":"L9"},"cols":80,"rows":24},{"bad":true}]}"#
        let list = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        #expect(Launch.started("L9", in: Launch.terminals(inList: list))?.address == "t9")
        #expect(Launch.terminals(inList: .null).isEmpty)
    }

    @Test func aCustomCommandIsQuotedForTheShell() {
        #expect(Launch.line(.command("echo 'hi' && ls"), folder: "/x")
            == #"s="${SHELL:-/bin/sh}"; exec "$s" -lic 'echo '\''hi'\'' && ls; exec "$0" -li' "$s""#)
    }

    @Test func theProbeTellsWindowsFromSh() {
        #expect(Launch.platform(probeOutput: "Windows_NT\r\n") == .windows)
        #expect(Launch.platform(probeOutput: "%OS%\n") == .unix, "sh prints it as is")
        #expect(Launch.platform(probeOutput: "") == .unix)
    }

    @Test func onWindowsItIsAPowerShellArgvFromTheUserProfile() {
        let p = Launch.runParams(.claude, folder: "", space: nil, platform: .windows)
        #expect(p["line"] == nil, "a line would go to cmd.exe")
        #expect(p["cwd"] == nil)
        #expect(p["argv"] == .array(["powershell.exe", "-NoLogo", "-NoExit", "-Command",
                                     "Set-Location -LiteralPath $HOME -ErrorAction Stop; & 'claude'"].map { .string($0) }))
        #expect(Launch.powershellArgv(.shell, folder: "~")
            == ["powershell.exe", "-NoLogo", "-NoExit", "-Command", "Set-Location -LiteralPath $HOME -ErrorAction Stop"])
    }

    @Test func onWindowsAHomeRelativeFolderIsJoinedToTheProfile() {
        let expected = "Set-Location -LiteralPath (Join-Path $HOME 'my code') -ErrorAction Stop; & 'codex'"
        #expect(Launch.powershellArgv(.codex, folder: "~\\my code").last == expected)
        #expect(Launch.powershellArgv(.codex, folder: " ~/my code ").last == expected)
        #expect(Launch.runParams(.codex, folder: "~/my code", space: nil, platform: .windows)["cwd"] == nil)
    }

    @Test func onWindowsAnAbsoluteFolderGoesAsCwd() {
        let space = Launch.Space(id: "sp1", name: "", folder: #"C:\Users\k\code"#, tabs: 1)
        let p = Launch.runParams(.shell, folder: #"C:\Users\k\code"#, space: space, platform: .windows)
        #expect(p["cwd"] == .string(#"C:\Users\k\code"#))
        #expect(p["argv"] == .array(["powershell.exe", "-NoLogo", "-NoExit"].map { .string($0) }), "just the shell, already there")
        #expect(p["labels"]?["herdr.space"] == .string("sp1"))
    }

    @Test func onWindowsACustomCommandRunsAsTypedAndFoldersAreQuoted() {
        #expect(Launch.powershellArgv(.command("npm run dev"), folder: #"D:\x"#)
            == ["powershell.exe", "-NoLogo", "-NoExit", "-Command", "npm run dev"])
        #expect(Launch.powershellArgv(.shell, folder: "~/it's").last == "Set-Location -LiteralPath (Join-Path $HOME 'it''s') -ErrorAction Stop")
        #expect(Launch.powershellQuote("a\u{2019}b") == "'a\u{2019}\u{2019}b'")
    }

    /// The line really runs: from home, in the person's shell, and the shell stays after.
    @Test func theLineRunsInAShellThatStays() throws {
        #if os(macOS)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let line = Launch.line(.command("pwd > '\(out.path)'"), folder: "")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", line]
        p.environment = ["HOME": NSHomeDirectory(), "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin"]
        let stdin = Pipe()
        p.standardInput = stdin
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try p.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data("exit 7\n".utf8))  // the shell that stays
        try stdin.fileHandleForWriting.close()
        p.waitUntilExit()
        #expect(try String(contentsOf: out, encoding: .utf8).trimmingCharacters(in: .newlines) == NSHomeDirectory())
        #expect(p.terminationStatus == 7, "after the command, a shell took over and ran `exit 7`")
        #endif
    }
}
