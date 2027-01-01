import Foundation

/// A stand-in for `hc connect` that answers like herdr-core would for the demo's made-up desk.
///
/// It speaks the framed protocol, so `FramedClient` runs for real against it: the hello, JSON-RPC
/// on channel 0, the event feed on channel 1 and each attached terminal on a channel of its own.
/// Nothing leaves the process: there is no socket, no process and no file behind it.
///
/// It also behaves enough to be driven: a permission or question can be answered (from the list, or
/// in the terminal), a message sent to an agent, an agent marked, snoozed or closed, a session
/// started. A real core's refusals are kept: a blocked agent won't take a plain message, and a key
/// is reported against the dialog it landed on, so the phone's own checks run as they do for real.
public actor DemoTransport: ByteTransport {
    private struct Failure: Error {
        var code: Int
        var message: String
        var kind: String?
    }

    public nonisolated let chunks: AsyncThrowingStream<Data, Error>
    private let sink: AsyncThrowingStream<Data, Error>.Continuation

    private let core: String
    /// How long an agent works after it was answered or sent something, before it finishes.
    private let turnDelay: Duration
    private let started = Date()

    private var buffer = Data()
    private var helloReceived = false
    private var closed = false
    private var seq: UInt64 = 1
    private var nextChannel: UInt32 = 2
    private var nextTerminal = 10
    private var agents: [String: DemoAgent]
    private var attached: [UInt32: String] = [:]
    private var typed: [UInt32: String] = [:]
    private var docs: [String: (value: JSONValue, version: Int)] = [:]
    private var heartbeat: Task<Void, Never>?
    private var finishing: [String: Task<Void, Never>] = [:]
    /// Frames to send right after the reply being built (an attach's first screen).
    private var afterReply: [Data] = []

    /// One per connect; a reconnect makes a new one, which starts the desk over.
    public init(_ machine: MachineAddress, turnDelay: Duration = .seconds(5)) {
        core = machine.host.split(separator: ".").first.map(String.init) ?? machine.host
        self.turnDelay = turnDelay
        let (stream, sink) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .unbounded)
        chunks = stream
        self.sink = sink
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        agents = Dictionary(DemoContent.agents(core: core, now: now).map { ($0.address, $0) }, uniquingKeysWith: { _, new in new })
        docs["|" + Launch.layoutDocument] = (DemoContent.layout(core: core), 1)
    }

    // MARK: - ByteTransport

    public func write(_ bytes: Data) async throws {
        guard !closed else { return }
        if heartbeat == nil {
            heartbeat = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(10))
                    await self?.beat()
                }
            }
        }
        buffer.append(bytes)
        if !helloReceived {
            guard let newline = buffer.firstIndex(of: 0x0A) else { return }
            let line = Data(buffer[buffer.startIndex..<newline])
            buffer.removeSubrange(buffer.startIndex...newline)
            helloReceived = true
            let id = (try? JSONDecoder().decode(JSONValue.self, from: line))?["id"]?.number ?? 0
            sendLine(.object(["jsonrpc": .string("2.0"), "id": .number(id), "result": .object([
                "core": .object(["id": .string("demo-\(core)"), "name": .string(core)]),
                "generation": .number(1), "features": .array([]), "methods": .array([]),
                "version": .string("0.0.0-demo"),
            ])]))
        }
        while let (channel, kind, payload) = FramedClient.takeFrame(&buffer) {
            handle(channel, kind, payload)
        }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        heartbeat?.cancel()
        finishing.values.forEach { $0.cancel() }
        sink.finish()
    }

    private func beat() {
        guard !closed else { return }
        feed(.object(["method": .string("heartbeat"), "params": .object([:])]))
    }

    // MARK: - Frames

    private func handle(_ channel: UInt32, _ kind: UInt8, _ payload: Data) {
        guard let kind = FrameKind(rawValue: kind) else { return }
        if channel == 0 {
            guard kind == .data, let message = try? JSONDecoder().decode(JSONValue.self, from: payload),
                  let id = message["id"]?.number, let method = message["method"]?.string else { return }
            respond(id: id, method: method, params: message["params"] ?? .object([:]))
            return
        }
        switch kind {
        case .data: input(channel, payload)
        case .close:
            attached[channel] = nil
            typed[channel] = nil
        default: break // sizes, credit and focus need no answer
        }
    }

    private func respond(id: Double, method: String, params: JSONValue) {
        var reply: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": .number(id)]
        do {
            reply["result"] = try call(method, params)
        } catch let failure as Failure {
            var error: [String: JSONValue] = ["code": .number(Double(failure.code)), "message": .string(failure.message)]
            if let kind = failure.kind { error["data"] = .object(["kind": .string(kind)]) }
            reply["error"] = .object(error)
        } catch {
            reply["error"] = .object(["code": .number(-32603), "message": .string("demo: \(error)")])
        }
        send(0, .data, encode(.object(reply)))
        for frame in afterReply { sink.yield(frame) }
        afterReply = []
    }

    private func sendLine(_ value: JSONValue) {
        sink.yield(encode(value) + Data([0x0A]))
    }

    private func feed(_ value: JSONValue) {
        send(1, .data, encode(value) + Data([0x0A]))
    }

    private func send(_ channel: UInt32, _ kind: FrameKind, _ payload: Data) {
        guard !closed else { return }
        sink.yield(FramedClient.frame(channel, kind, payload))
    }

    private func encode(_ value: JSONValue) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }

    private func json<T: Encodable>(_ value: T) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))) ?? .null
    }

    // MARK: - Methods

    private func call(_ method: String, _ params: JSONValue) throws -> JSONValue {
        switch method {
        case "events.subscribe":
            return .object(["seq": .number(Double(seq)), "channel": .number(1),
                            "terminals": .array(agents.values.map { json($0.terminal) })])
        case "terminal.list": return .object(["terminals": .array(agents.values.map { json($0.terminal) })])
        case "terminal.get": return json(try agent(params).terminal)
        case "terminal.read": return .object(["text": .string(try agent(params).screen.joined(separator: "\n"))])
        case "terminal.attach": return try attach(params)
        case "terminal.keys": return try keys(params)
        case "terminal.send": return try sendText(params)
        case "terminal.label": return try label(params)
        case "terminal.kill": return try kill(params)
        case "terminal.run": return try run(params)
        case "terminal.put": return .object(["path": .string("/tmp/demo-image.png")])
        case "machine.list": return machineList()
        case "machine.exec": return exec(params)
        case "doc.get":
            let key = docKey(params)
            let doc = docs[key]
            return .object(["value": doc?.value ?? .null, "version": .number(Double(doc?.version ?? 0))])
        case "doc.set":
            let key = docKey(params)
            let version = (docs[key]?.version ?? 0) + 1
            docs[key] = (params["value"] ?? .null, version)
            return .object(["version": .number(Double(version))])
        default:
            throw Failure(code: -32601, message: "The demo doesn't do \(method).", kind: "unsupported")
        }
    }

    private func docKey(_ params: JSONValue) -> String {
        (params["on"]?.string ?? "") + "|" + (params["name"]?.string ?? "")
    }

    private func agent(_ params: JSONValue) throws -> DemoAgent {
        guard let address = params["terminal"]?.string, let found = agents[address] else {
            throw Failure(code: -32004, message: "No such terminal.", kind: "not_found")
        }
        return found
    }

    /// `machine.list`: the studio reaches a machine that is asleep; the laptop reaches none.
    private func machineList() -> JSONValue {
        guard core == "studio" else { return .object(["machines": .array([])]) }
        let since = (started.timeIntervalSince1970 - 25 * 60) * 1000
        return .object(["machines": .array([.object([
            "name": .string(DemoContent.asleepMachine), "state": .string("unreachable"), "since_ms": .number(since),
        ])])])
    }

    // MARK: - Terminals

    private func attach(_ params: JSONValue) throws -> JSONValue {
        var found = try agent(params)
        if let cols = params["cols"]?.number { found.terminal.cols = Int(cols) }
        if let rows = params["rows"]?.number { found.terminal.rows = Int(rows) }
        agents[found.address] = found
        let channel = nextChannel
        nextChannel += 1
        attached[channel] = found.address
        afterReply.append(FramedClient.frame(channel, .data, Screens.paint(found.screen)))
        return .object(["channel": .number(Double(channel)), "terminal": json(found.terminal), "automatic_input": .bool(false)])
    }

    /// Keys for the dialog on screen, as the core takes them. Its answer says what the status was
    /// as the key was written, so the phone can tell the key met the dialog it was meant for.
    private func keys(_ params: JSONValue) throws -> JSONValue {
        let found = try agent(params)
        var words: [String] = []
        if case .array(let list)? = params["keys"] { words = list.compactMap(\.string) }
        let reply: JSONValue = .object([
            "status": found.terminal.status.map { .string($0.state) } ?? .null,
            "turn": .number(Double(found.terminal.turn)),
        ])
        if found.isBlocked { dialogKeys(found.address, words) }
        return reply
    }

    private func dialogKeys(_ address: String, _ words: [String]) {
        guard let first = words.first, words.count == 1, let found = agents[address] else { return }
        let permission = found.terminal.blockedRecords.first?.status.kind == "permission"
        switch first {
        case "esc": declined(address)
        case "3" where permission: declined(address)
        case "1", "2", "enter": answered(address)
        default:
            // Another option of a question menu: any number answers it.
            if Int(first) != nil, !permission { answered(address) }
        }
    }

    /// Text sent to a terminal: refused while a dialog is up unless it is forced (an answer).
    private func sendText(_ params: JSONValue) throws -> JSONValue {
        let found = try agent(params)
        let text = params["text"]?.string ?? ""
        let forced = params["force"] == .bool(true)
        let reply: JSONValue = .object([
            "status": found.terminal.status.map { .string($0.state) } ?? .null,
            "turn": .number(Double(found.terminal.turn)),
        ])
        if found.isBlocked {
            guard forced else {
                throw Failure(code: -32010, message: "The agent is waiting on a dialog: answer it first.", kind: "blocked")
            }
            answered(found.address)
        } else {
            prompted(found.address, text)
        }
        return reply
    }

    private func label(_ params: JSONValue) throws -> JSONValue {
        var found = try agent(params)
        if case .object(let changes)? = params["labels"] {
            for (key, value) in changes {
                let text = value.string ?? ""
                found.terminal.labels[key] = text.isEmpty ? nil : text
            }
        }
        agents[found.address] = found
        emit("labels", found.address, .object(["labels": json(found.terminal.labels)]))
        return json(found.terminal)
    }

    private func kill(_ params: JSONValue) throws -> JSONValue {
        var found = try agent(params)
        agents[found.address] = nil
        finishing[found.address]?.cancel()
        finishing[found.address] = nil
        emit("removed", found.address, .null)
        found.terminal.state = "finished"
        found.terminal.status = nil
        return json(found.terminal)
    }

    /// A new session: an idle agent in the folder asked for.
    private func run(_ params: JSONValue) throws -> JSONValue {
        let address = "t\(nextTerminal)"
        nextTerminal += 1
        let line = params["line"]?.string ?? ""
        let codex = line.contains("codex")
        let folder = params["cwd"]?.string ?? DemoContent.home
        var labels: [String: String] = [:]
        if case .object(let given)? = params["labels"] {
            for (key, value) in given { labels[key] = value.string }
        }
        let name = codex ? "codex" : "claude"
        let terminal = Terminal(address: address, cwd: folder, status: AgentStatus(state: "idle", app: codex ? "codex" : "claude-code"),
                                turn: 0, statusMs: UInt64(Date().timeIntervalSince1970 * 1000), labels: labels, argv: [name],
                                foreground: Foreground(pid: 60000 + nextTerminal, name: name, argv: [name], cwd: folder))
        var created = DemoAgent(terminal: terminal, screen: [
            codex ? " Codex" : " Claude Code", " \(folder)", "", "> ",
        ])
        created.terminal.title = "New session"
        agents[address] = created
        emit("created", address, json(created.terminal))
        return json(created.terminal)
    }

    // MARK: - What an answer does

    private var now: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    /// The dialog was answered Yes (or an option picked): the agent works on, then finishes.
    private func answered(_ address: String) {
        guard var found = agents[address], let after = found.after else { return }
        stripDialog(&found)
        found.screen += after.working
        if let id = after.toolID {
            var chat = DemoChat(session: "resume-\(address)", cwd: found.terminal.cwd)
            chat.result(id, after.toolResult ?? "")
            found.transcript += chat.lines
        }
        found.terminal.status = AgentStatus(state: "working", title: after.workingTitle, app: found.terminal.status?.app)
        found.terminal.records = [:]
        found.terminal.statusMs = now
        agents[address] = found
        emitStatus(found)
        paint(address, after.working)
        finishLater(address, after: after)
    }

    /// The dialog was declined: the turn ends at once, and the agent waits for its next prompt.
    private func declined(_ address: String) {
        guard var found = agents[address] else { return }
        stripDialog(&found)
        found.screen += ["  ⎿  Declined. Waiting for what to do instead."]
        found.terminal.turn += 1
        found.terminal.status = AgentStatus(state: "idle", app: found.terminal.status?.app)
        found.terminal.records = [:]
        found.terminal.statusMs = now
        found.terminal.labels[AgentLabels.seen] = String(found.terminal.turn)
        agents[address] = found
        emit("turn", address, .object(["turn": .number(Double(found.terminal.turn))]))
        emit("labels", address, .object(["labels": json(found.terminal.labels)]))
        emitStatus(found)
        paint(address, ["  ⎿  Declined. Waiting for what to do instead."])
    }

    /// A message typed to an agent that wasn't waiting: it works, then answers that this is a demo.
    private func prompted(_ address: String, _ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var found = agents[address] else { return }
        var chat = DemoChat(session: "typed-\(address)-\(found.terminal.turn)", cwd: found.terminal.cwd)
        chat.user(text)
        found.transcript += chat.lines
        found.screen += ["", "> \(text)", "", "✻ Working… (esc to interrupt)"]
        found.terminal.status = AgentStatus(state: "working", app: found.terminal.status?.app)
        found.terminal.statusMs = now
        agents[address] = found
        emitStatus(found)
        paint(address, ["", "> \(text)", "", "✻ Working… (esc to interrupt)"])
        let reply = "This is the demo, so nothing is running: your message (“\(String(text.prefix(80)))”) went nowhere."
        finishLater(address, after: DemoAgent.After(toolID: nil, toolResult: nil, working: [], workingTitle: "",
                                                    epilogue: reply, epilogueScreen: ["", "● " + reply]))
    }

    private func finishLater(_ address: String, after: DemoAgent.After) {
        finishing[address]?.cancel()
        let delay = turnDelay
        finishing[address] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.finish(address, after)
        }
    }

    private func finish(_ address: String, _ after: DemoAgent.After) {
        guard var found = agents[address], !closed else { return }
        var chat = DemoChat(session: "done-\(address)-\(found.terminal.turn)", cwd: found.terminal.cwd)
        chat.say(after.epilogue)
        found.transcript += chat.lines
        found.screen += after.epilogueScreen
        found.terminal.turn += 1
        found.terminal.status = AgentStatus(state: "done", app: found.terminal.status?.app)
        found.terminal.statusMs = now
        agents[address] = found
        finishing[address] = nil
        emit("turn", address, .object(["turn": .number(Double(found.terminal.turn))]))
        emitStatus(found)
        paint(address, after.epilogueScreen)
    }

    /// Drops the dialog (from its rule down) from the screen.
    private func stripDialog(_ found: inout DemoAgent) {
        if let rule = found.screen.lastIndex(where: { $0.hasPrefix("───") }) {
            found.screen.removeSubrange(max(0, rule - 1)...)
        }
    }

    // MARK: - Typing in an attached terminal

    private func input(_ channel: UInt32, _ bytes: Data) {
        guard let address = attached[channel], let found = agents[address] else { return }
        let raw = [UInt8](bytes)
        if found.isBlocked {
            // Keys for the dialog: a number, Enter or Esc. Anything else is ignored, as a menu would.
            if raw == [0x1B] { dialogKeys(address, ["esc"]) }
            else if raw == [0x0D] { dialogKeys(address, ["enter"]) }
            else if raw.count == 1, (0x31...0x39).contains(raw[0]) { dialogKeys(address, [String(UnicodeScalar(raw[0]))]) }
            return
        }
        var line = typed[channel] ?? ""
        for scalar in String(decoding: bytes, as: UTF8.self).unicodeScalars {
            switch scalar {
            case "\r", "\n":
                send(channel, .data, Data("\r\n".utf8))
                let text = line
                line = ""
                prompted(address, text)
            case "\u{7F}", "\u{08}":
                if !line.isEmpty {
                    line.removeLast()
                    send(channel, .data, Data("\u{08} \u{08}".utf8))
                }
            default:
                if scalar.value >= 0x20, scalar.value != 0x7F {
                    line.unicodeScalars.append(scalar)
                    send(channel, .data, Data(String(scalar).utf8))
                }
            }
        }
        typed[channel] = line
    }

    /// New lines on every terminal showing this agent.
    private func paint(_ address: String, _ lines: [String]) {
        guard !lines.isEmpty else { return }
        let text = lines.map { "\r\n" + $0 }.joined()
        for (channel, shown) in attached where shown == address {
            send(channel, .data, Data(text.utf8))
        }
    }

    // MARK: - The event feed

    private func emit(_ type: String, _ address: String, _ data: JSONValue) {
        seq += 1
        feed(.object(["method": .string("event"), "params": .object([
            "seq": .number(Double(seq)), "type": .string(type), "terminal": .string(address), "data": data,
        ])]))
    }

    private func emitStatus(_ found: DemoAgent) {
        emit("status", found.address, .object([
            "status": json(found.terminal.status), "records": .object([:]),
            "status_ms": .number(Double(found.terminal.statusMs ?? 0)),
        ]))
    }

    // MARK: - machine.exec

    /// The few commands the phone runs on a machine, answered with what they would print.
    private func exec(_ params: JSONValue) -> JSONValue {
        var argv: [String] = []
        if case .array(let list)? = params["argv"] { argv = list.compactMap(\.string) }
        if argv.count >= 10, argv[0] == "sh", argv[2] == Transcript.readScript { return transcript(argv) }
        let line = params["line"]?.string ?? ""
        let out: String
        switch line {
        case Launch.platformProbe: out = "%OS%\n"
        case PlanLimits.readLine: out = DemoContent.planLimits(now: Date())
        case FolderChoice.homeProbe(.unix): out = DemoContent.home
        case _ where line.contains("herdr-check-complete"): out = "herdr-has:claude\nherdr-has:codex\n\nherdr-check-complete\n"
        default: out = ""
        }
        return execResult(code: 0, out)
    }

    private func execResult(code: Int, _ stdout: String) -> JSONValue {
        .object(["code": .number(Double(code)), "stdout": .string(Data(stdout.utf8).base64EncodedString()),
                 "stderr": .string(""), "timed_out": .bool(false)])
    }

    /// One slice of an agent's session file, as `Transcript.readScript` prints it.
    private func transcript(_ argv: [String]) -> JSONValue {
        let pid = Int(argv[4])
        guard let found = agents.values.first(where: { $0.terminal.foreground?.pid == pid }), !found.transcript.isEmpty else {
            return execResult(code: 3, "")
        }
        let file = Data((found.transcript.joined(separator: "\n") + "\n").utf8)
        let path = "\(DemoContent.home)/.claude/projects/demo/\(found.address.replacingOccurrences(of: "/", with: "-")).jsonl"
        let known = argv[7], offset = Int(argv[8]) ?? -1, budget = max(1, Int(argv[9]) ?? 1)
        let size = file.count
        let start = known == path && offset >= 0 && offset <= size ? offset : (size > budget ? size - budget : 0)
        var out = Data("session\t\(size)\t\(start)\t\(path)\n".utf8)
        if start < size { out += file[start..<min(size, start + budget)] }
        return .object(["code": .number(0), "stdout": .string(out.base64EncodedString()),
                        "stderr": .string(""), "timed_out": .bool(false)])
    }
}
