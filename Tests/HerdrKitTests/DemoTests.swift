import Foundation
import Testing
@testable import HerdrKit

enum DemoTestError: Error { case missing(String) }

@Suite struct DemoSwitchTests {
    @Test func theLaunchArgumentTurnsItOn() {
        #expect(Demo.requested(arguments: ["Kelpie", "-KelpieDemo"], environment: [:]))
        #expect(Demo.requested(arguments: ["Kelpie", "-KelpieDemo", "YES"], environment: [:]))
        #expect(Demo.requested(arguments: ["Kelpie", "-KelpieDemo", "-other"], environment: [:]))
        #expect(Demo.requested(arguments: ["Kelpie"], environment: ["KELPIE_DEMO": "1"]))
    }

    @Test func nothingElseDoes() {
        #expect(!Demo.requested(arguments: ["Kelpie"], environment: [:]))
        #expect(!Demo.requested(arguments: ["Kelpie", "-KelpieDemo", "NO"], environment: [:]))
        #expect(!Demo.requested(arguments: ["Kelpie", "-KelpieDemoX"], environment: [:]))
        #expect(!Demo.requested(arguments: ["Kelpie"], environment: ["KELPIE_DEMO": "0"]))
        // The argument decides when both are there.
        #expect(!Demo.requested(arguments: ["Kelpie", "-KelpieDemo", "0"], environment: ["KELPIE_DEMO": "1"]))
    }

    @Test func demoMachinesCanNeverResolve() {
        #expect(Demo.machines.count == 2)
        for machine in Demo.machines {
            #expect(Demo.owns(machine))
            #expect(machine.host.hasSuffix(".invalid"))
        }
        #expect(!Demo.owns(MachineAddress(host: "studio.example.net", user: "demo")))
        #expect(!Demo.owns(MachineAddress(host: "evil.demo.invalid.example.net", user: "demo")))
    }
}

/// The demo desk, through the real client, board and answer checks.
@Suite struct DemoDeskTests {
    /// A connected client, its board kept up by the feed, and a way to wait for the board to change.
    final class Desk: @unchecked Sendable {
        let client: FramedClient
        private let lock = NSLock()
        private var _board = AttentionBoard()
        private var task: Task<Void, Never>?
        var board: AttentionBoard { lock.withLock { _board } }

        init(_ host: String, turnDelay: Duration = .milliseconds(80)) async throws {
            let transport = DemoTransport(MachineAddress(host: host + Demo.hostSuffix, user: "demo"), turnDelay: turnDelay)
            client = FramedClient(transport: transport)
            try await client.start()
            let (snapshot, notes) = try await client.subscribe()
            lock.withLock { _board.apply(snapshot) }
            task = Task { [weak self] in
                for await note in notes { self?.lock.withLock { _ = self?._board.apply(note) } }
            }
        }

        deinit { task?.cancel() }

        func item(_ address: String) -> AttentionItem? { board.items.first { $0.terminal.address == address } }

        func asked(_ address: String) throws -> Asked {
            guard let item = item(address), let asked = Asked(item) else { throw DemoTestError.missing(address) }
            return asked
        }

        /// A transcript parsed the way the chat reads it.
        func chat(_ address: String) async throws -> Transcript.Conversation {
            guard let read = try await client.transcript(address, known: nil, from: nil, budget: 1 << 20) else {
                throw DemoTestError.missing(address)
            }
            var cursor = Transcript.Cursor(budget: 1 << 20)
            return Transcript.Conversation(lines: cursor.take(read).lines)
        }

        func menu(_ address: String) async throws -> Choices {
            guard let menu = Choices.parse(try await client.screen(address)) else { throw DemoTestError.missing(address) }
            return menu
        }

        func until(_ what: String = "", _ ok: () -> Bool) async -> Bool {
            for _ in 0..<100 {
                if ok() { return true }
                try? await Task.sleep(for: .milliseconds(30))
            }
            return ok()
        }
    }

    @Test func theStudioShowsEveryState() async throws {
        let desk = try await Desk("studio")
        let states = Dictionary(uniqueKeysWithValues: desk.board.items.map { ($0.terminal.address, $0.attention) })
        #expect(states["t1"] == .needsYou)
        #expect(states["t2"] == .needsYou)
        #expect(states["t3"] == .working)
        #expect(states["t4"] == .doneUnseen)
        #expect(states["t5"] == .idle)
        #expect(states["cabin/t1"] == .working)
        #expect(desk.item("t1")?.blocked?.status.kind == "permission")
        #expect(desk.item("t2")?.blocked?.status.kind == "question")
    }

    @Test func theLaptopHasAnErrorAndASnoozedAgent() async throws {
        let desk = try await Desk("laptop")
        #expect(desk.item("t1")?.attention == .working)
        #expect(desk.item("t2")?.attention == .error)
        #expect(desk.item("t3")?.isSnoozed == true)
    }

    @Test func theStudioSaysItsOtherMachineIsAsleep() async throws {
        let desk = try await Desk("studio")
        let list = try await desk.client.call("machine.list", [:])
        let away = Reach.away(machineList: list)
        #expect(away.keys.sorted() == ["cabin"])
        #expect(try await Desk("laptop").client.call("machine.list", [:])["machines"] == .array([]))
    }

    @Test func theMenusReadLikeRealOnes() async throws {
        let desk = try await Desk("studio")
        let permission = try await desk.menu("t1")
        #expect(permission.permission)
        #expect(permission.options.first?.label == "Yes")
        let question = try await desk.menu("t2")
        #expect(question.options.map(\.label) == ["Postgres", "SQLite", "Keep both"])
        #expect(question.options.first?.recommended == true)
        #expect(Choices.parse(try await desk.client.screen("t3")) == nil)
    }

    @Test func approvingGoesThroughTheRealChecksThenTheAgentWorksAndFinishes() async throws {
        let desk = try await Desk("studio")
        let asked = try desk.asked("t1")
        let before = try #require(desk.item("t1")?.terminal.turn)
        try await desk.client.answer(.approve, to: asked, confirm: Confirmation(interval: .milliseconds(5)))
        #expect(await desk.until { desk.item("t1")?.attention == .working })
        #expect(await desk.until { desk.item("t1")?.attention == .doneUnseen })
        #expect(desk.item("t1")?.terminal.turn == before + 1)
    }

    @Test func answeringTwiceIsRefusedByTheRealGuard() async throws {
        let desk = try await Desk("studio")
        let asked = try desk.asked("t1")
        try await desk.client.answer(.approve, to: asked)
        await #expect(throws: AnswerError.self) { try await desk.client.answer(.approve, to: asked) }
    }

    @Test func aMenuOptionAnswersAQuestion() async throws {
        let desk = try await Desk("studio")
        let menu = try await desk.menu("t2")
        try await desk.client.answer(.choose(2, key: menu.key), to: try desk.asked("t2"),
                                     confirm: Confirmation(interval: .milliseconds(5)))
        #expect(await desk.until { desk.item("t2")?.attention == .working })
    }

    @Test func denyingEndsTheTurnAndLeavesItIdle() async throws {
        let desk = try await Desk("studio")
        try await desk.client.answer(.deny, to: try desk.asked("t1"))
        #expect(await desk.until { desk.item("t1")?.attention == .idle })
        #expect(try await desk.client.screen("t1").contains("Declined"))
    }

    @Test func aPlainMessageIsRefusedWhileADialogIsUp() async throws {
        let desk = try await Desk("studio")
        await #expect(throws: RPCError.self) { try await desk.client.prompt("hello", terminal: "t1") }
        #expect(desk.item("t1")?.attention == .needsYou)
    }

    @Test func aMessageToAnIdleAgentGetsAnHonestReply() async throws {
        let desk = try await Desk("studio")
        try await desk.client.prompt("add a test", terminal: "t5")
        #expect(await desk.until { desk.item("t5")?.attention == .working })
        #expect(await desk.until { desk.item("t5")?.terminal.status?.state == "done" })
        let chat = try await desk.chat("t5")
        #expect(chat.finalAnswer?.contains("This is the demo") == true)
    }

    @Test func theChatReadsLikeARealSession() async throws {
        let desk = try await Desk("studio")
        let chat = try await desk.chat("t4")
        #expect(chat.finalAnswer?.contains("Release notes for 0.4") == true)
        #expect(chat.entries.contains { if case .user = $0.kind { true } else { false } })
        // The waiting one ends in a tool call that hasn't run.
        let tools = try await desk.chat("t1").entries.compactMap { entry -> Transcript.Conversation.Tool? in
            if case .tool(let tool) = entry.kind { tool } else { nil }
        }
        #expect(tools.last?.result == nil)
        #expect(tools.last?.summary.contains("rm -rf") == true)
    }

    @Test func attachingPaintsTheScreen() async throws {
        let desk = try await Desk("studio")
        let attachment = try await desk.client.attach(terminal: "t2", cols: 80, rows: 24)
        var seen = Data()
        for await event in attachment.events {
            if case .data(let bytes) = event { seen += bytes }
            if String(decoding: seen, as: UTF8.self).contains("Keep both") { break }
        }
        #expect(String(decoding: seen, as: UTF8.self).contains("Which database"))
    }

    @Test func typingIntoAnAttachedTerminalAnswersADialog() async throws {
        let desk = try await Desk("studio")
        let attachment = try await desk.client.attach(terminal: "t1", cols: 80, rows: 24)
        await desk.client.input(attachment.channel, Data("1".utf8))
        #expect(await desk.until { desk.item("t1")?.attention == .working })
    }

    @Test func marksAndClosingWork() async throws {
        let desk = try await Desk("studio")
        let marked = try await desk.client.call("terminal.label", AgentLabels.params("t5", [AgentLabels.mute: "1"])).decode(Terminal.self)
        #expect(AgentLabels.isMuted(marked.labels))
        #expect(await desk.until { desk.item("t5")?.muted == true })
        let ended = try await desk.client.kill("t5")
        #expect(Close.ended(ended))
        #expect(await desk.until { desk.item("t5") == nil })
    }

    @Test func aNewSessionAppearsIdle() async throws {
        let desk = try await Desk("laptop")
        let made = try await desk.client.call("terminal.run", Launch.runParams(.claude, folder: "~", space: nil)).decode(Terminal.self)
        #expect(await desk.until { desk.item(made.address) != nil })
        #expect(desk.item(made.address)?.attention == .idle)
    }

    @Test func machineCommandsAnswerLikeAUnixMachine() async throws {
        let desk = try await Desk("studio")
        let probe = try await desk.client.call("machine.exec", ["line": .string(Launch.platformProbe)])
        #expect(Launch.platform(probeOutput: Discovery.execText(probe, "stdout")) == .unix)
        let limits = try await desk.client.call("machine.exec", ["line": .string(PlanLimits.readLine)])
        let accounts = PlanLimits.readings(Discovery.execText(limits, "stdout"), from: "studio")
        #expect(accounts.count == 1)
        #expect(accounts.first?.fiveHour?.used == 34)
        let home = try await desk.client.call("machine.exec", ["line": .string(FolderChoice.homeProbe(.unix))])
        #expect(FolderChoice.home(probeOutput: Discovery.execText(home, "stdout")) == "/Users/demo")
    }

    @Test func theSpacesGroupTheList() async throws {
        let desk = try await Desk("studio")
        let doc = try await desk.client.call("doc.get", ["name": .string(Launch.layoutDocument)])
        let spaces = Launch.spaces(doc)
        #expect(spaces.map(\.title) == ["Orchard API", "Release 0.4", "Tides"])
        let groups = SpaceGroups.group(desk.board.items, space: { (machine: "studio", id: SpaceGroups.spaceID($0.terminal.labels)) },
                                       spaces: ["studio": spaces])
        #expect(groups.compactMap(\.title).contains("Orchard API"))
    }

    @Test func nothingInTheDemoNamesARealPlace() async throws {
        for host in ["studio", "laptop"] {
            let desk = try await Desk(host)
            var text = ""
            for item in desk.board.items {
                text += String(decoding: try JSONEncoder().encode(item.terminal), as: UTF8.self)
                text += try await desk.client.screen(item.terminal.address)
            }
            for banned in ["ts.net", "tailscale", "@gmail", "/Users/k/", "kfiducia"] {
                #expect(!text.contains(banned))
            }
        }
    }
}

@Suite struct DemoNotificationGateTests {
    @Test func withoutADemoEverythingIsHandled() {
        #expect(Demo.notificationGate(demoRunning: false, answers: true) == .proceed)
        #expect(Demo.notificationGate(demoRunning: false, answers: false) == .proceed)
    }

    @Test func duringTheDemoNothingReachesTheRealModel() {
        #expect(Demo.notificationGate(demoRunning: true, answers: false) == .ignore)
    }

    @Test func aButtonDuringTheDemoSaysItAnsweredNothing() {
        #expect(Demo.notificationGate(demoRunning: true, answers: true) == .tellNotAnswered)
    }
}
