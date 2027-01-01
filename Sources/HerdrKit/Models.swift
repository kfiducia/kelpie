import Foundation

/// What a program says it is doing (one OSC 7501 record). The words are the
/// program's own; herdr-core does not translate them.
public struct AgentStatus: Codable, Equatable, Sendable {
    /// idle, working, done, blocked or error.
    public var state: String
    /// permission, question or auth (only while blocked, when the program said).
    public var kind: String?
    public var msg: String?
    public var title: String?
    public var app: String?
    public var progress: Int?

    public init(state: String, kind: String? = nil, msg: String? = nil, title: String? = nil, app: String? = nil, progress: Int? = nil) {
        self.state = state
        self.kind = kind
        self.msg = msg
        self.title = title
        self.app = app
        self.progress = progress
    }

    public var isBlocked: Bool { state == "blocked" }
    public var isWorking: Bool { state == "working" }
}

/// What runs in a terminal right now (herdr-core's `foreground`: the foreground process
/// group's leader), as the core reads it about twice a second.
public struct Foreground: Codable, Equatable, Sendable {
    public var pid: Int?
    /// Its name as the OS has it (`node`, `vim`, `claude`).
    public var name: String
    public var argv: [String]
    public var cwd: String?

    public init(pid: Int? = nil, name: String, argv: [String] = [], cwd: String? = nil) {
        self.pid = pid
        self.name = name
        self.argv = argv
        self.cwd = cwd
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try? c.decodeIfPresent(Int.self, forKey: .pid)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        argv = try c.decodeIfPresent([String].self, forKey: .argv) ?? []
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
    }
}

/// The parts of a herdr-core terminal the phone needs. Unknown fields are ignored.
public struct Terminal: Codable, Equatable, Sendable, Identifiable {
    /// `t7` here, `machine/t7` on a machine the core reaches.
    public var address: String
    public var name: String?
    /// The terminal's own title (OSC 0/2): Claude Code sets it to what the session is about.
    public var title: String?
    public var cwd: String
    /// "live" or "finished".
    public var state: String
    public var status: AgentStatus?
    /// Goes up each time the status leaves `working`.
    public var turn: UInt64
    /// When the status word last changed (ms). A new dialog changes it even
    /// when the turn and the message stay the same.
    public var statusMs: UInt64?
    /// Status records by id, e.g. one per sub-agent.
    public var records: [String: AgentStatus]
    public var labels: [String: String]
    public var parent: String?
    public var cols: Int
    public var rows: Int
    /// The command it started with.
    public var argv: [String]
    /// What runs in it now; nil once it has finished (or from a core that doesn't say).
    public var foreground: Foreground?

    public var id: String { address }

    /// What the desktop tab shows for this terminal: fleet's own label first, then
    /// the terminal's title, the status title, its name, and last its folder.
    public var displayName: String {
        let candidates = [labels["fleet.shown"], title, status?.title, name]
        for candidate in candidates {
            if let cleaned = candidate.map(Self.cleanTitle), !cleaned.isEmpty { return cleaned }
        }
        return (cwd as NSString).lastPathComponent
    }

    /// Drops the spinner or status glyphs programs put in front of their title ("✳ Fix it").
    static func cleanTitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = trimmed.firstIndex { $0.isLetter || $0.isNumber } ?? trimmed.endIndex
        return String(trimmed[start...])
    }

    /// The machine part of the address; nil for this core's own terminals.
    public var machine: String? {
        guard let slash = address.lastIndex(of: "/") else { return nil }
        return String(address[..<slash])
    }

    enum CodingKeys: String, CodingKey {
        case address, name, title, cwd, state, status, turn, records, labels, parent, cols, rows, argv, foreground
        case statusMs = "status_ms"
    }

    public init(address: String, name: String? = nil, cwd: String = "/", state: String = "live",
                status: AgentStatus? = nil, turn: UInt64 = 0, statusMs: UInt64? = nil, records: [String: AgentStatus] = [:],
                labels: [String: String] = [:], parent: String? = nil, cols: Int = 80, rows: Int = 24,
                argv: [String] = [], foreground: Foreground? = nil) {
        self.argv = argv
        self.foreground = foreground
        self.address = address
        self.name = name
        self.cwd = cwd
        self.state = state
        self.status = status
        self.turn = turn
        self.statusMs = statusMs
        self.records = records
        self.labels = labels
        self.parent = parent
        self.cols = cols
        self.rows = rows
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        address = try c.decode(String.self, forKey: .address)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? "/"
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "live"
        status = try c.decodeIfPresent(AgentStatus.self, forKey: .status)
        turn = try c.decodeIfPresent(UInt64.self, forKey: .turn) ?? 0
        statusMs = try c.decodeIfPresent(UInt64.self, forKey: .statusMs)
        records = try c.decodeIfPresent([String: AgentStatus].self, forKey: .records) ?? [:]
        labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        cols = try c.decodeIfPresent(Int.self, forKey: .cols) ?? 80
        rows = try c.decodeIfPresent(Int.self, forKey: .rows) ?? 24
        // Only for the program's tile: one the phone can't read never drops the terminal.
        argv = (try? c.decodeIfPresent([String].self, forKey: .argv)) ?? []
        foreground = try? c.decodeIfPresent(Foreground.self, forKey: .foreground)
    }
}

/// `hello`'s answer: who the core is and what it can do.
public struct Hello: Decodable, Equatable, Sendable {
    public struct Core: Decodable, Equatable, Sendable {
        public var id: String
        public var name: String
    }
    public var core: Core
    public var generation: Int
    public var features: [String]
    public var methods: [String]
    /// The core's version, e.g. "0.1.23" (older cores may not say).
    public var version: String? = nil
}

/// `events.subscribe`'s answer: a snapshot, after which events with a higher seq follow.
public struct Snapshot: Decodable, Equatable, Sendable {
    public var seq: UInt64
    public var terminals: [Terminal]
}

/// One fact change from `events.subscribe`.
public struct CoreEvent: Decodable, Equatable, Sendable {
    public var seq: UInt64
    /// created, lost, restarted, keep, finished, removed, status, turn, title, labels, size, doc.
    public var type: String
    public var terminal: String?
    public var data: JSONValue?
}

/// `terminal.keys`' answer.
public struct KeysResult: Decodable, Equatable, Sendable {
    public var status: String?
    public var turn: UInt64
}
