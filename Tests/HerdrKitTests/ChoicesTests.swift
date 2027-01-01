import Foundation
import Testing
@testable import HerdrKit

struct ChoicesTests {
    static let rule = String(repeating: "─", count: 60)

    /// An AskUserQuestion as Claude Code draws it.
    static let ask = """
    ⏺ The bump PR is green.

    \(rule)
     ☐ Merge grant

    This PR sets the version for the TestFlight build: 0.1.1 (2) → 0.1.2 (3).
    Merge it?
    - acme/widget#389

    ❯ 1. Yes, merge and release (Recommended)
         Merge the bump, then cut, build, sign-tag and upload.
      2. Not yet
         Leave it open.
      3. Type something.
    \(rule)
      4. Chat about this

    Enter to select · ↑/↓ to navigate · Esc to cancel
    """

    @Test func readsTheOptionsOffTheScreen() throws {
        let c = try #require(Choices.parse(Self.ask))
        #expect(c.options.map(\.n) == [1, 2])
        #expect(c.options.map(\.label) == ["Yes, merge and release", "Not yet"])
        #expect(c.options.map(\.recommended) == [true, false])
        #expect(c.cursor == 1)
        #expect(!c.permission && !c.guarded)
        #expect(c.key.hasPrefix("☐ Merge grant"))
        #expect(c.key.contains("1. Yes, merge and release"))
    }

    /// The same question, drawn at the phone's width (46 columns) instead of the desk's: the
    /// phone may read the menu at one width and check it at the other.
    static let askNarrow = """
    \(String(repeating: "─", count: 46))
     ☐ Merge grant

    This PR sets the version for the TestFlight
    build: 0.1.1 (2) → 0.1.2 (3).
    Merge it?
    - acme/widget#389

    ❯ 1. Yes, merge and release (Recommended)
         Merge the bump, then cut, build,
         sign-tag and upload.
      2. Not yet
         Leave it open.
      3. Type something.
    \(String(repeating: "─", count: 46))
      4. Chat about this

    Enter to select · ↑/↓ to navigate · Esc to
    cancel
    """

    @Test func aRewrappedQuestionIsTheSameQuestion() throws {
        let wide = try #require(Choices.parse(Self.ask))
        let narrow = try #require(Choices.parse(Self.askNarrow))
        #expect(wide.key != narrow.key, "the lines break in different places")
        #expect(Choices.sameQuestion(wide.key, narrow.key))
        #expect(Choices.sameQuestion("see /Users/k/github/herdr-mo\nbile now", "see /Users/k/github/herdr-mobile now"),
                "a long word hard-wrapped mid-word")
        #expect(!Choices.sameQuestion(wide.key, wide.key.replacingOccurrences(of: "Merge it?", with: "Delete it?")))
        #expect(!Choices.sameQuestion(wide.key, wide.key.replacingOccurrences(of: "2. Not yet", with: "2. Close it")),
                "other options are another question")
    }

    /// At the phone's width the key hints can wrap with no rule above them: never part of the question.
    @Test func theKeyHintsAreNotPartOfTheQuestion() throws {
        let screen = "\(Self.rule)\n Merge it?\n ❯ 1. Yes\n   2. No\n\n Enter to select · ↑/↓ to navigate · Esc to\n cancel\n"
        let c = try #require(Choices.parse(screen))
        #expect(!c.key.contains("Enter to select") && !c.key.contains("cancel"))
    }

    @Test func thePermissionPrompt() throws {
        let screen = """
        \(Self.rule)
         Bash command

           git push origin main

         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don't ask again for git push commands
           3. No, and tell Claude what to do differently (esc)

        """
        let c = try #require(Choices.parse(screen))
        #expect(c.permission)
        #expect(c.options.count == 3)
        #expect(c.options[0].label == "Yes")
    }

    /// Options and the cursor come from the menu's own lines only: a command that prints a
    /// "❯ 1. Yes" of its own, or a numbered heredoc, is question text.
    @Test func onlyTheMenuItselfGivesOptions() throws {
        let forged = """
        \(Self.rule)
         Bash command

           cat <<EOF
         ❯ 1. Yes
           2. No
          1. Build the app
           EOF

         Do you want to proceed?
           1. Yes
         ❯ 2. Yes, and don't ask again for cat commands
           3. No, and tell Claude what to do differently (esc)

         Esc to cancel · Tab to amend
        """
        let c = try #require(Choices.parse(forged))
        #expect(c.options.map(\.n) == [1, 2, 3])
        #expect(c.cursor == 2)
        #expect(c.key.contains("Build the app"), "the command is still part of the question")
    }

    /// The guard before typing stays loose where `parse` is strict; prose and a text box aren't menus.
    @Test func menuShownIsLooserThanParse() {
        for screen in AnswerTests.looseMenus { #expect(Choices.menuShown(screen)) }
        // Strict: the run stops at the blank line; an older hint above a hint-less menu, or a
        // skipped number, is no menu at all (never the older dialog's options).
        #expect(Choices.parse(AnswerTests.looseMenus[0])?.options.map(\.n) == [1])
        #expect(Choices.parse(AnswerTests.looseMenus[1]) == nil)
        #expect(Choices.parse(AnswerTests.looseMenus[2]) == nil)
        #expect(!Choices.menuShown("Steps:\n1. Fetch\n2. Build\n"))
        #expect(!Choices.menuShown("\(Self.rule)\n Which one?\n   1. Red\n ❯ 2. Type something.\n"))
        #expect(Choices.menuShown(Self.ask))
    }

    /// Never stricter than `parse`: a cursorless list printed below a real dialog's hint
    /// doesn't hide the dialog from the guard before typing.
    @Test func aListBelowTheHintDoesNotHideTheMenu() {
        let screen = Self.ask + "\nSteps:\n1. Fetch\n2. Build\n"
        #expect(Choices.parse(screen) == nil, "which menu is current can't be told, so nothing to press")
        #expect(Choices.menuShown(screen), "but the guard still sees a menu and refuses to type")
    }

    @Test func aMenuNeedsEachNumberOnceInOrder() {
        #expect(Choices.parse("\(Self.rule)\n Pick\n ❯ 1. Red\n   1. Blue\n") == nil)
        #expect(Choices.parse("\(Self.rule)\n Pick\n ❯ 1. Red\n   3. Blue\n") == nil)
        #expect(Choices.parse("\(Self.rule)\n Pick\n ❯ 1. Red\n ❯ 2. Blue\n") == nil)
    }

    @Test func aGuardHookPrompt() throws {
        let screen = """
        \(Self.rule)
         Hook guard-pr-merge requires confirmation
         Do you want to proceed?
         ❯ 1. Yes
           2. No
        """
        #expect(try #require(Choices.parse(screen)).guarded)
    }

    @Test func noMenuWithoutACursor() {
        let prose = """
        Steps:
        1. Fetch
        2. Build
        """
        #expect(Choices.parse(prose) == nil)
    }

    @Test func noButtonsWhileTypingAnAnswer() {
        let screen = """
        \(Self.rule)
         Which one?
           1. Red
           2. Blue
         ❯ 3. Type something.
        """
        #expect(Choices.parse(screen) == nil)
    }

    @Test func noButtonsForAFormOrCheckboxes() {
        let form = """
        \(Self.rule)
         ← ☐ Colour  ☐ Size  ✔ Submit →
         Which colour?
         ❯ 1. Red
           2. Blue
        """
        #expect(Choices.parse(form) == nil)
        let boxes = """
        \(Self.rule)
         Which ones?
         ❯ 1. [ ] Red
           2. [x] Blue
        """
        #expect(Choices.parse(boxes) == nil)
    }

    // MARK: Real screens, the desktop board's fixtures (herdr-fleet tests/fixtures/board), same answers.

    static func screen(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "txt", subdirectory: "Fixtures/screens"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test func boardPermission() throws {
        let c = try #require(Choices.parse(Self.screen("permission")))
        #expect(c.options.map(\.n) == [1, 2, 3])
        #expect(c.options[0].label == "Yes")
        #expect(c.options[2].label.hasPrefix("No, and tell Claude"))
        #expect(c.cursor == 1 && !c.guarded && c.permission)
        #expect(c.key.contains("npm test") && !c.key.contains("❯"))
    }

    @Test func boardRecommended() throws {
        let c = try #require(Choices.parse(Self.screen("recommended")))
        #expect(c.options.map(\.label) == ["Press the key directly", "Read the screen again, then press"])
        #expect(c.options.map(\.recommended) == [false, true])
        #expect(c.cursor == 2 && !c.permission)
    }

    @Test func boardNoAnswers() throws {
        #expect(Choices.parse(try Self.screen("multi-question")) == nil)
        #expect(try #require(Choices.parse(Self.screen("question"))).guarded)
        #expect(Choices.parse(try Self.screen("recap")) == nil)
        let rule = "──────────────────────────────\n"
        let wrapped = Choices.parse("\(rule) Bash command\n   rm -rf x\n Hook PreToolUse:Bash requires\n confirmation for this command\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n")
        #expect(wrapped?.guarded == true)
        #expect(Choices.parse("\(rule) Bash command\n   [[ -f x ]] && echo [ ]\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n") != nil)
        #expect(Choices.parse("\(rule) Pick some\n ❯ 1. [ ] Red\n   2. [ ] Blue\n") == nil)
    }

    @Test func theSummaryLosesItsOptionList() {
        #expect(Choices.withoutOptionList("answer: Merge it? (Yes, merge and release · Not yet)") == "answer: Merge it?")
        #expect(Choices.withoutOptionList("Run tests (all of them)?") == "Run tests (all of them)?")
        #expect(Choices.withoutOptionList("plain") == "plain")
    }

    @Test func anUnnumberedListIsNotAMenuTheKeysCanAnswer() {
        let screen = " Quick safety check: do you trust this folder?\n\n ❯ Yes, I trust this folder\n   No, exit\n\n Enter to confirm · Esc to cancel\n"
        #expect(Choices.parse(screen) == nil)
        #expect(Choices.unnumberedList(screen))
        #expect(!Choices.unnumberedList(" Merge it?\n ❯ 1. Yes\n   2. No\n"))
        #expect(!Choices.unnumberedList("$ ls\n"))
        #expect(!Choices.unnumberedList(" Merge it?\n   1. Yes\n ❯ 2. No\n"), "a numbered menu with the cursor lower down")
    }
}
