import Foundation
import Testing
@testable import HerdrKit

/// Notes from a Mac (`state: "note"`, the shared contract): the dialog fields are left out.
@Suite struct NotePushTests {
    func decode(_ text: String) throws -> PushMessage {
        try JSONDecoder().decode(PushMessage.self, from: Data(text.utf8))
    }

    @Test func aNoteWithoutDialogFieldsDecodes() throws {
        let note = try decode(#"{"core":"studio","terminal":"","title":"Deploy","body":"Waiting for you to log in","state":"note"}"#)
        #expect(note.isNote)
        #expect(note.turn == 0)
        #expect(note.shownText == "Waiting for you to log in")
        // Nothing to answer, nothing to open: no buttons.
        #expect(note.category == "")
    }

    @Test func aNoteNamingATerminalOffersOpen() throws {
        let note = try decode(#"{"core":"m2air","terminal":"t7","title":"Look","state":"note","turn":null}"#)
        #expect(note.category == "HERDR_INFO")
        #expect(note.shownText == "")
    }

    @Test func agentPushesAreUnchanged() throws {
        let blocked = try decode(#"{"core":"studio","terminal":"t2","title":"fix","state":"blocked","kind":"permission","turn":4,"status_ms":9,"msg":"Allow?"}"#)
        #expect(!blocked.isNote)
        #expect(blocked.turn == 4 && blocked.statusMs == 9)
        #expect(blocked.category == "HERDR_PERMISSION")
        #expect(try decode(#"{"core":"s","terminal":"t1","title":"x","state":"blocked","turn":1}"#).shownText == "Waiting on you")
        // And a round trip through the encoder still reads back.
        let again = try JSONDecoder().decode(PushMessage.self, from: JSONEncoder().encode(blocked))
        #expect(again == blocked)
    }

    @Test func anAgentPushMissingItsDialogFieldsIsRefused() {
        // Read as unreadable, so the lock screen keeps the generic text and offers no buttons.
        #expect(throws: (any Error).self) {
            try decode(#"{"core":"s","terminal":"t1","title":"x","state":"blocked","kind":"permission"}"#)
        }
        #expect(throws: (any Error).self) {
            try decode(#"{"core":"s","title":"x","state":"done","turn":2}"#)
        }
    }

    @Test func aNoteDoesNotMoveTheGlanceCounts() {
        var s = GlanceSnapshot()
        let before = s
        s.apply(PushMessage(core: "studio", terminal: "", title: "Deploy", state: "note", turn: 0), nowMs: 5)
        #expect(s == before)
    }
}

@Suite struct InAppPushTests {
    @Test func anAgentTheAppShowsIsQuietANoteIsNot() {
        let agent = PushMessage(core: "studio", terminal: "t2", title: "fix", state: "blocked", kind: "permission", turn: 1)
        #expect(agent.quietInApp(agentShownInApp: true))
        #expect(!agent.quietInApp(agentShownInApp: false), "a machine the phone isn't connected to: still shown")
        let note = PushMessage(core: "studio", terminal: "t2", title: "Deploy", state: "note", turn: 0)
        #expect(!note.quietInApp(agentShownInApp: true), "notes have no place in the app")
        let done = PushMessage(core: "studio", terminal: "t2", title: "fix", state: "done", turn: 2)
        #expect(!done.quietInApp(agentShownInApp: true), "no in-app pop-up for done: the system banner stays")
    }
}
