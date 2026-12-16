#if os(macOS)
import Foundation
import Testing
@testable import HerdrKit

/// Starts a throwaway command on this Mac's real core the way the phone does (no space label,
/// so nothing opens on screen; removed when it exits). Run with HERDR_PROBE=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["HERDR_PROBE"] == "1"))
struct LaunchLiveTests {
    @Test func startsASessionTheWayThePhoneDoes() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        try await client.start()
        var params = Launch.runParams(.command("echo herdr-launch-probe; exit 0"), folder: NSHomeDirectory(), space: nil)
        params["rm"] = .bool(true)
        let result = try await client.call("terminal.run", params, timeout: .seconds(30))
        let terminal = try result.decode(Terminal.self)
        print("probe: started \(terminal.address) in \(terminal.cwd) state \(terminal.state)")
        #expect(terminal.address.hasPrefix("t"))
        #expect(terminal.cwd == NSHomeDirectory())
        await client.close()
    }

    /// The core keeps the phone's launch tag, and `terminal.list` shows it: how a start whose
    /// answer was lost is found instead of started twice.
    @Test func aTaggedStartCanBeFoundInTheList() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        try await client.start()
        let launch = UUID().uuidString
        var params = Launch.runParams(.command("sleep 5; exit 0"), folder: NSHomeDirectory(), space: nil, launch: launch)
        params["rm"] = .bool(true)
        let result = try await client.call("terminal.run", params, timeout: .seconds(30))
        let terminal = try result.decode(Terminal.self)
        #expect(terminal.labels[Launch.launchLabel] == launch)
        let list = try await client.call("terminal.list", [:])
        let found = Launch.started(launch, in: Launch.terminals(inList: list))
        print("probe: tagged start \(terminal.address), found in list as \(found?.address ?? "nothing")")
        #expect(found?.address == terminal.address)
        await client.close()
    }

    /// Closing ends a session the phone started, shell wrapper and all (the line re-opens a
    /// shell when its program exits, so this checks the kill reaches past that too).
    @Test func closingEndsASessionThePhoneStarted() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        try await client.start()
        var params = Launch.runParams(.command("sleep 600"), folder: NSHomeDirectory(), space: nil)
        params["rm"] = .bool(true)
        let started = try await client.call("terminal.run", params, timeout: .seconds(30)).decode(Terminal.self)
        #expect(started.state == "live")
        // Started with `rm`, so the core removes it as it ends and answers not_found (seen on
        // herdr-core, 2026-12-12): the phone must take that as closed.
        do {
            let closed = try await client.call("terminal.kill", Close.params(started.address), timeout: Close.timeout)
                .decode(Terminal.self)
            print("probe: closed \(closed.address), state \(closed.state)")
            #expect(Close.ended(closed))
        } catch {
            print("probe: closed \(started.address), core said \(error)")
            #expect(Close.isGone(error))
        }
        let list = Launch.terminals(inList: try await client.call("terminal.list", [:]))
        #expect(!list.contains { $0.address == started.address && $0.state == "live" })
        await client.close()
    }

    /// Reads this Mac's plan usage file the way the phone does (needs Claude Code's status line
    /// to have written it here).
    @Test func readsThePlanUsageFile() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        try await client.start()
        let result = try await client.call("machine.exec", ["line": .string(PlanLimits.readLine), "timeout": .number(10)],
                                           timeout: .seconds(15))
        let accounts = PlanLimits.merge(PlanLimits.readings(Discovery.execText(result, "stdout"), from: "here"))
        let summary = PlanLimits.summary(accounts)
        print("probe: plan usage \(summary?.words ?? "none"), as of \(accounts.first.map { PlanLimits.ago($0.at) } ?? "-")")
        #expect(result["code"]?.number == 0)
        #expect(summary != nil)
        await client.close()
    }

    /// The phone's own starts don't ask to be removed: the kill answers with the finished
    /// terminal. (Removed afterwards, so the probe leaves nothing behind.)
    @Test func closingAKeptSessionReturnsItFinished() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        try await client.start()
        let params = Launch.runParams(.command("sleep 600"), folder: NSHomeDirectory(), space: nil)
        let started = try await client.call("terminal.run", params, timeout: .seconds(30)).decode(Terminal.self)
        let closed = try await client.call("terminal.kill", Close.params(started.address), timeout: Close.timeout)
            .decode(Terminal.self)
        print("probe: closed \(closed.address), state \(closed.state)")
        #expect(closed.address == started.address)
        #expect(Close.ended(closed))
        _ = try? await client.call("terminal.rm", ["terminal": .string(started.address)])
        await client.close()
    }

    /// Keep desk size: the phone watches as an observer and types through a second viewer at the
    /// desk's size. Its typing reaches the program and the desk's size stays; when the desk
    /// resizes, the observer hears it and the typing viewer follows. One `hc connect` stands in
    /// for the Mac's window, another for the phone. Types only into a `cat` it starts itself, after
    /// a burst of output bigger than the core's window, which the typing viewer never credits:
    /// the observer must still get all of it.
    @Test func typingWithoutResizingTheDesk() async throws {
        let desk = FramedClient(transport: try ProcessTransport())
        try await desk.start()
        let phone = FramedClient(transport: try ProcessTransport())
        try await phone.start()
        var params = Launch.runParams(.command("read line; yes keep-desk-flood | head -n 60000; echo flood-done; cat"),
                                      folder: NSHomeDirectory(), space: nil)
        params["rm"] = .bool(true)
        let started = try await phone.call("terminal.run", params, timeout: .seconds(30)).decode(Terminal.self)
        let address = started.address
        func size() async throws -> String {
            let t = try await phone.callDecoding("terminal.get", ["terminal": .string(address)], as: Terminal.self)
            return "\(t.cols)x\(t.rows)"
        }

        // The desk's window: 150x40, and it reads what it's sent.
        let deskView = try await desk.attach(terminal: address, cols: 150, rows: 40, history: 0)
        let deskReader = Task {
            for await case .data(let bytes) in deskView.events { await desk.credit(deskView.channel, bytes.count) }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await size() == "150x40")

        // The phone: an observer to watch (its own size is ignored), and a typing viewer at the desk's size.
        let watch = try await phone.attach(terminal: address, cols: 60, rows: 20, observe: true, resizeNotifications: true)
        #expect(watch.terminal.cols == 150 && watch.terminal.rows == 40)
        // Why a second viewer: the core drops what an observer types (checked below).
        await phone.input(watch.channel, Data("observer-typed\r".utf8))
        var grid = DeskGrid(cols: watch.terminal.cols, rows: watch.terminal.rows)
        let typing = try await phone.attach(terminal: address, cols: grid.cols, rows: grid.rows, history: 0, resumed: true)
        let typingDrain = Task { for await _ in typing.events {} }
        #expect(try await size() == "150x40")

        var seen = Data()
        /// Whether the observer's last few KB hold `text` (searching all of it each time is slow).
        func saw(_ text: String) -> Bool { seen.suffix(8192).range(of: Data(text.utf8)) != nil }
        var events = watch.events.makeAsyncIterator()
        /// Reads the observer until `done` says so (or 10 s pass).
        func watchUntil(_ done: (StreamEvent) -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline, let event = await events.next() {
                if case .data(let bytes) = event {
                    seen.append(bytes)
                    await phone.credit(watch.channel, bytes.count)
                }
                if done(event) { return true }
            }
            return false
        }

        #expect(grid.resizeBeforeTyping() == nil)
        await phone.input(typing.channel, Data("keep-desk-probe\r".utf8))
        #expect(await watchUntil { _ in saw("keep-desk-probe") })
        #expect(await watchUntil { _ in saw("flood-done") })
        print("probe: the observer read \(seen.count) bytes while the typing viewer credited none")
        try await Task.sleep(for: .milliseconds(300))
        let afterTyping = try await size()
        print("probe: after the phone typed, \(address) is \(afterTyping) (desk 150x40)")
        #expect(afterTyping == "150x40")

        // The desk's window changes size: the observer hears it before the repaint.
        await desk.resize(deskView.channel, cols: 132, rows: 36)
        let heard = await watchUntil { event in
            if case .resized(let cols, let rows) = event { grid.follow(cols: cols, rows: rows) }
            return grid.cols == 132 && grid.rows == 36
        }
        #expect(heard)
        // The next keystroke first catches the typing viewer up, so it doesn't put 150x40 back.
        if let catchUp = grid.resizeBeforeTyping() { await phone.resize(typing.channel, cols: catchUp.cols, rows: catchUp.rows) }
        await phone.input(typing.channel, Data("second-line\r".utf8))
        #expect(await watchUntil { _ in saw("second-line") })
        try await Task.sleep(for: .milliseconds(300))
        let afterResize = try await size()
        print("probe: after the desk resized and the phone typed again, \(afterResize) (desk 132x36)")
        #expect(afterResize == "132x36")
        #expect(seen.range(of: Data("observer-typed".utf8)) == nil)

        await phone.detach(typing.channel)
        await phone.detach(watch.channel)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await size() == "132x36")
        typingDrain.cancel()
        deskReader.cancel()
        await desk.detach(deskView.channel)
        _ = try? await phone.call("terminal.kill", Close.params(address), timeout: Close.timeout)
        _ = try? await phone.call("terminal.rm", ["terminal": .string(address)])
        await desk.close()
        await phone.close()
    }

    /// Keep desk size's known limit: a key the phone sends before it hears that the desk resized
    /// (within about one round trip) takes the size back to the old one, because the core gives
    /// the size to whichever viewer typed last. It happens once, never loops: the phone follows
    /// what it hears, and the desk takes its size back with its next key or resize. An engine
    /// reply (automatic input) never moves the size. Types only into a `cat` it starts itself.
    @Test func aKeyRacingADeskResizeSnapsBackOnceThenCatchesUp() async throws {
        let desk = FramedClient(transport: try ProcessTransport())
        try await desk.start()
        let phone = FramedClient(transport: try ProcessTransport())
        try await phone.start()
        var params = Launch.runParams(.command("cat"), folder: NSHomeDirectory(), space: nil)
        params["rm"] = .bool(true)
        let address = try await phone.call("terminal.run", params, timeout: .seconds(30)).decode(Terminal.self).address
        func size() async throws -> String {
            try? await Task.sleep(for: .milliseconds(300))
            let t = try await phone.callDecoding("terminal.get", ["terminal": .string(address)], as: Terminal.self)
            return "\(t.cols)x\(t.rows)"
        }
        let deskView = try await desk.attach(terminal: address, cols: 150, rows: 40, history: 0)
        let deskReader = Task { for await case .data(let b) in deskView.events { await desk.credit(deskView.channel, b.count) } }
        let watch = try await phone.attach(terminal: address, cols: 60, rows: 20, observe: true, resizeNotifications: true)
        var grid = DeskGrid(cols: watch.terminal.cols, rows: watch.terminal.rows)
        let typing = try await phone.attach(terminal: address, cols: grid.cols, rows: grid.rows, history: 0, resumed: true)
        let typingDrain = Task { for await _ in typing.events {} }
        await phone.input(typing.channel, Data("a\r".utf8))
        #expect(try await size() == "150x40")

        // The desk resizes; the phone hasn't read the notice yet.
        await desk.resize(deskView.channel, cols: 132, rows: 36)
        #expect(try await size() == "132x36")
        // An engine reply with the old size doesn't move it.
        await phone.automaticInput(typing.channel, Data("\u{1b}[1;1R".utf8))
        #expect(try await size() == "132x36")
        // A key with the old size does: the race.
        await phone.input(typing.channel, Data("b\r".utf8))
        let raced = try await size()
        print("probe: a key racing the desk's resize left \(raced) (desk wanted 132x36)")
        #expect(raced == "150x40")

        // The phone hears both changes, in order, and ends on what the terminal now is: it has
        // nothing to send, so it doesn't bounce the size back.
        var heard: [String] = []
        var events = watch.events.makeAsyncIterator()
        /// Reads the observer, following its resizes, until the last ones heard are `last`.
        func hear(_ last: [String]) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while heard.suffix(last.count) != last[...], ContinuousClock.now < deadline, let event = await events.next() {
                switch event {
                case .data(let b): await phone.credit(watch.channel, b.count)
                case .resized(let cols, let rows):
                    heard.append("\(cols)x\(rows)")
                    grid.follow(cols: cols, rows: rows)
                default: break
                }
            }
        }
        await hear(["132x36", "150x40"])
        print("probe: the observer heard \(heard)")
        #expect(heard.suffix(2) == ["132x36", "150x40"])
        let nothing = grid.resizeBeforeTyping()
        #expect(nothing == nil)

        // The desk takes its size back with its next key; then the phone types without moving it.
        await desk.input(deskView.channel, Data("c\r".utf8))
        #expect(try await size() == "132x36")
        await hear(["132x36"])
        if let catchUp = grid.resizeBeforeTyping() { await phone.resize(typing.channel, cols: catchUp.cols, rows: catchUp.rows) }
        await phone.input(typing.channel, Data("d\r".utf8))
        let settled = try await size()
        print("probe: after the desk's next key and the phone's catch-up, \(settled)")
        #expect(settled == "132x36")

        typingDrain.cancel()
        deskReader.cancel()
        await phone.detach(typing.channel)
        await phone.detach(watch.channel)
        await desk.detach(deskView.channel)
        _ = try? await phone.call("terminal.kill", Close.params(address), timeout: Close.timeout)
        _ = try? await phone.call("terminal.rm", ["terminal": .string(address)])
        await desk.close()
        await phone.close()
    }

    /// Unread, snooze and mute are plain terminal labels the desktop reads too: set them the
    /// way the phone does, see `terminal.get` show them, then clear them with empty values.
    /// Only on a throwaway terminal this probe starts (and closes, `rm`, so it's removed).
    @Test func marksAreLabelsTheCoreKeeps() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        try await client.start()
        var params = Launch.runParams(.command("sleep 600"), folder: NSHomeDirectory(), space: nil)
        params["rm"] = .bool(true)
        let started = try await client.call("terminal.run", params, timeout: .seconds(30)).decode(Terminal.self)
        let address = started.address
        let until = Date().addingTimeInterval(3600)
        let set = AgentMark.markUnread.changes([:], now: Date(), turn: 0)
            .merging(AgentMark.snooze(until: until).changes([:], now: Date(), turn: 0)) { $1 }
            .merging(AgentMark.mute.changes([:], now: Date(), turn: 0)) { $1 }
            .merging(AgentMark.park.changes(for: started, now: Date())) { $1 }
        let answer = try await client.call("terminal.label", AgentLabels.params(address, set))
        print("probe: labelled \(address), core answered \(answer)")
        var got = try await client.callDecoding("terminal.get", ["terminal": .string(address)], as: Terminal.self)
        #expect(AgentLabels.isUnread(got.labels))
        #expect(AgentLabels.isMuted(got.labels))
        #expect(AgentLabels.snoozedUntil(got.labels) == AgentLabels.ms(until))
        #expect(AgentLabels.settledOf(got.labels)?.turn == started.turn)
        var board = AttentionBoard()
        board.upsert(got)
        let item = board.item(for: got, now: Date())
        #expect(item.unread && item.muted && item.isSnoozed && item.isParked)

        let clear = AgentMark.markRead.changes(got.labels, now: Date(), turn: 0)
            .merging(AgentMark.unsnooze.changes(got.labels, now: Date(), turn: 0)) { $1 }
            .merging(AgentMark.unmute.changes(got.labels, now: Date(), turn: 0)) { $1 }
            .merging(AgentMark.unpark.changes(got.labels, now: Date(), turn: 0)) { $1 }
        _ = try await client.call("terminal.label", AgentLabels.params(address, clear))
        got = try await client.callDecoding("terminal.get", ["terminal": .string(address)], as: Terminal.self)
        print("probe: cleared, labels now \(got.labels)")
        #expect(got.labels[AgentLabels.unread] == nil)
        #expect(got.labels[AgentLabels.snooze] == nil)
        #expect(got.labels[AgentLabels.mute] == nil)
        #expect(got.labels[AgentLabels.settled] == nil)
        _ = try? await client.call("terminal.kill", Close.params(address), timeout: Close.timeout)
        await client.close()
    }

    /// A slash command goes in through the safe send path: typed, then Enter, into a plain
    /// shell this probe starts (the shell runs it as a command). Removed afterwards.
    @Test func aCommandIsTypedThroughTheSafeSendPath() async throws {
        let client = FramedClient(transport: try ProcessTransport())
        try await client.start()
        var params = Launch.runParams(.command("cat"), folder: NSHomeDirectory(), space: nil)
        params["rm"] = .bool(true)
        let started = try await client.call("terminal.run", params, timeout: .seconds(30)).decode(Terminal.self)
        try await client.sendCommand("/herdr-probe-command", to: started.address)
        var screen = ""
        for _ in 0..<40 where !screen.contains("/herdr-probe-command") {
            try await Task.sleep(for: .milliseconds(250))
            screen = try await client.screen(started.address)
        }
        print("probe: sent a command to \(started.address), screen shows it: \(screen.contains("/herdr-probe-command"))")
        #expect(screen.contains("/herdr-probe-command"))
        _ = try? await client.call("terminal.kill", Close.params(started.address), timeout: Close.timeout)
        await client.close()
    }
}
#endif
