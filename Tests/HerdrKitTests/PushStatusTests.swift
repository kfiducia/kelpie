import Foundation
import Testing
@testable import HerdrKit

@Suite struct PushStatusTests {
    private func doc(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    // MARK: Wire

    @Test func aMacsWordOnThisPhoneIsRead() throws {
        // As herdr-app's `status_doc` writes it.
        let value = try doc(#"""
        {"v":1,"core":"studio","phones":{
          "me":{"ok_ms":1700000000000,"error":"refused","error_ms":1700000001000},
          "other":{"off":true},
          "gone":{"removed":true}}}
        """#)
        #expect(PushStatus.entry(in: value, ids: ["me"]) == .init(okMs: 1_700_000_000_000, error: .refused, errorMs: 1_700_000_001_000))
        #expect(PushStatus.entry(in: value, ids: ["other"]) == .init(off: true))
        #expect(PushStatus.entry(in: value, ids: ["gone"]) == .init(removed: true))
        // Found under an older id of this phone.
        #expect(PushStatus.entry(in: value, ids: ["new", "me"])?.error == .refused)
        #expect(PushStatus.entry(in: value, ids: ["nobody"]) == nil)
    }

    @Test func anUnknownOrMissingDocumentSaysNothing() throws {
        #expect(PushStatus.entry(in: nil, ids: ["me"]) == nil, "an older Herdr writes no document")
        #expect(PushStatus.entry(in: .null, ids: ["me"]) == nil)
        #expect(PushStatus.entry(in: try doc(#"{"v":2,"phones":{"me":{"off":true}}}"#), ids: ["me"]) == nil, "a newer format")
        // An error kind added later still reads as a failure, and a non-true flag as false.
        let odd = try doc(#"{"v":1,"phones":{"me":{"error":"something_new","off":"yes"}}}"#)
        #expect(PushStatus.entry(in: odd, ids: ["me"]) == .init(error: .failed))
    }

    // MARK: The machines menu

    @Test func onlyProblemsShow() {
        #expect(PushStatus.line(core: "studio", .init(okMs: 5)) == nil, "getting alerts: nothing new")
        #expect(PushStatus.line(core: "studio", .init()) == nil, "nothing sent yet: nothing to say")
        #expect(PushStatus.line(core: "studio", .init(off: true)) == "studio: alerts off on this Mac")
        #expect(PushStatus.line(core: "studio", .init(okMs: 5, error: .failed, errorMs: 6)) == "studio: last alert failed")
        #expect(PushStatus.line(core: "studio", .init(error: .refused))?.hasPrefix("studio: last alert failed (") == true)
        #expect(PushStatus.line(core: "studio", .init(error: .noRoute)) == "studio: can't send alerts to this phone yet")
        #expect(PushStatus.line(core: "studio", .init(error: .failed, off: true, removed: true))?.hasPrefix("studio: this phone was removed") == true,
                "removed says so before anything else")
    }

    @Test func linesAreByNameAndQuiet() {
        let lines = PushStatus.lines(["id-b": .init(off: true), "id-a": .init(error: .failed), "id-c": .init(okMs: 1)],
                                     name: { ["id-a": "sixteen", "id-b": "m2air", "id-c": "studio"][$0] ?? $0 })
        #expect(lines == ["m2air: alerts off on this Mac", "sixteen: last alert failed"])
    }

    @Test func aRemovedPhoneLeavesItsRecordOff() {
        #expect(PushStatus.blocksRegistration(.init(removed: true)))
        let off = PushStatus.Entry(off: true)
        let blocked = PushStatus.blocksRegistration(off)
        #expect(blocked == false, "switched off: still registered, so it can be switched on")
        #expect(!PushStatus.blocksRegistration(nil))
    }

    @Test func fetchReadsTheDocumentOnTheRightMachine() async throws {
        let core = StatusCore(docs: ["herdr-app-push-status": try doc(#"{"v":1,"phones":{"me":{"off":true}}}"#)])
        #expect(try await PushStatus.fetch(ids: ["me"], with: core, on: "m2air") == .init(off: true))
        #expect(await core.asked == [["name": .string("herdr-app-push-status"), "on": .string("m2air")]], "not removed: one read")
        #expect(try await PushStatus.fetch(ids: ["me"], with: StatusCore(docs: [:])) == nil, "no document yet")
    }

    @Test func hostileNumbersReadAsMissingAndNeverTrap() throws {
        let value = try doc(#"{"v":1,"phones":{"me":{"ok_ms":1e30,"error":"failed","error_ms":-5},"b":{"ok_ms":1.5},"c":{"ok_ms":18446744073709551616}}}"#)
        #expect(PushStatus.entry(in: value, ids: ["me"]) == .init(error: .failed))
        #expect(PushStatus.entry(in: value, ids: ["b"]) == .init())
        #expect(PushStatus.entry(in: value, ids: ["c"]) == .init(), "one past UInt64's range")
        // Not an object, or phones not an object: nothing.
        #expect(PushStatus.entry(in: try doc(#"{"v":1,"phones":{"me":7}}"#), ids: ["me"]) == nil)
        #expect(PushStatus.entry(in: try doc(#"{"v":1,"phones":[]}"#), ids: ["me"]) == nil)
        #expect(PushStatus.entry(in: try doc(#"{"v":"1","phones":{"me":{}}}"#), ids: ["me"]) == nil)
    }

    @Test func removedCountsOnlyWhileThePhonesRecordIsGone() async throws {
        let removed = try doc(#"{"v":1,"phones":{"me":{"removed":true}}}"#)
        // The Mac removed it: its record is gone.
        let real = StatusCore(docs: ["herdr-app-push-status": removed, "herdr-mobile-devices": try doc(#"{"other":{}}"#)])
        #expect(PushStatus.blocksRegistration(try await PushStatus.fetch(ids: ["me"], with: real, on: "studio")))
        #expect(await real.asked.last == ["name": .string("herdr-mobile-devices"), "on": .string("studio")])
        // Forged: the record is still there (under an older id too), so it registers as before.
        let forged = StatusCore(docs: ["herdr-app-push-status": removed, "herdr-mobile-devices": try doc(#"{"old":{}}"#)])
        let entry = try await PushStatus.fetch(ids: ["me", "old"], with: forged)
        #expect(entry == .init())
        #expect(!PushStatus.blocksRegistration(entry))
        #expect(PushStatus.effective(.init(off: true), ids: ["me"], devices: nil) == .init(off: true), "only removed is checked")
    }

    @Test func aFailedReadThrowsSoTheCallerKeepsWhatItKnew() async throws {
        await #expect(throws: RPCError.self) { try await PushStatus.fetch(ids: ["me"], with: StatusCore(docs: [:], failing: true)) }
    }
}

/// Answers `doc.get` from `docs` by name (missing: no value), recording what was asked.
actor StatusCore: CoreCalling {
    let docs: [String: JSONValue]
    let failing: Bool
    private(set) var asked: [[String: JSONValue]] = []

    init(docs: [String: JSONValue], failing: Bool = false) {
        self.docs = docs
        self.failing = failing
    }

    func call(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
        guard method == "doc.get", !failing else { throw RPCError.server(code: -1, message: "unexpected \(method)") }
        asked.append(params)
        return .object(["version": .number(1), "value": docs[params["name"]?.string ?? ""] ?? .null])
    }

    func claim(_ asked: Asked) -> Bool { true }
    func release(_ asked: Asked) {}
}
