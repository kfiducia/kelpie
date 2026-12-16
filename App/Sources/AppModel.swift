import Foundation
import HerdrKit
import Network
import NIOSSH
import Observation
import UIKit
import UserNotifications

/// One row across all machines.
struct Row: Identifiable, Equatable {
    var machine: String
    var item: AttentionItem
    /// The agent across machines (`Reach.key`: `core/tN`), set on the list's rows; empty on a row
    /// made elsewhere (a fresh start), which then goes by `id`.
    var agent = ""
    /// Its machine is offline (asleep, shut, out of reach) since then: what the row shows is the
    /// last thing seen there, not a running agent. Set on the list's rows.
    var offlineSince: Date?
    var id: String { machine + "|" + item.id }
    var isOffline: Bool { offlineSince != nil }

    /// Which agent this is, whichever machine the list reaches it through right now: a screen or
    /// banner keeps finding its agent when that route changes (its own Mac drops or comes back).
    var agentKey: String { agent.isEmpty ? id : agent }

    /// The same agent as `other`.
    func same(_ other: Row) -> Bool {
        !agent.isEmpty && !other.agent.isEmpty ? agent == other.agent : id == other.id
    }

    /// One prompt: the agent, its turn and which dialog. A new prompt gets a new key.
    var promptKey: String {
        let t = item.terminal
        return "\(agentKey)|\(t.turn)|\(t.statusMs ?? 0)|\(item.blocked?.record ?? "")"
    }
}

/// One machine's connection (HerdrKit's `LinkState`; `Freshness` is HerdrKit's too).
typealias Link = LinkState

@MainActor @Observable
final class AppModel {
    private(set) var machines: [MachineAddress] = []
    private(set) var boards: [String: AttentionBoard] = [:]
    private(set) var links: [String: Link] = [:]
    var lastError: String?
    var publicKeyLine: String?

    /// One framed connection per machine: calls, the event feed and open terminals.
    private var calls: [String: FramedClient] = [:]
    private var feeds: [String: Task<Void, Never>] = [:]
    private static let machinesKey = "machines.v1"

    /// When each machine's feed last said anything (an event or its heartbeat, every ~15 s).
    private(set) var lastHeard: [String: Date] = [:]
    /// A feed silent this long is dead, even if the socket hasn't noticed (a network switch).
    static let silentLimit = ReconnectPolicy.silentLimit
    /// Failed attempts in a row per machine, for backing off.
    private var attempts: [String: Int] = [:]
    private var retries: [String: Task<Void, Never>] = [:]
    /// The app is in front: only then does it keep connections up.
    private var active = false
    /// When the app last came to the front, then when Face ID finished: waits for a connection
    /// count from here (see `ReconnectPolicy.clientWaitExpired`).
    private var activeSince = ContinuousClock.now
    /// Face ID is up: a terminal's wait for its machine doesn't run down meanwhile.
    private var unlocking = false
    private var watchdog: Task<Void, Never>?
    private let paths = NWPathMonitor()
    private var pathKey: String?
    /// Bumped whenever a machine gets a new connection, so open terminals re-attach.
    private(set) var connectionEpoch: [String: Int] = [:]

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.machinesKey),
           let saved = try? JSONDecoder().decode([MachineAddress].self, from: data) {
            machines = saved
        }
        Diagnostics.note("model init, \(machines.count) machine(s)")
        // Key work talks to the Secure Enclave and the Keychain: keep it off the main thread.
        Task.detached { [weak self] in
            do {
                try KeyStore.ensureKey()
                let line = KeyStore.publicKeyLine
                KeyStore.writePublicKeyFile(line)
                Diagnostics.note("key ok: \(line != nil ? "public key readable" : "public key NOT readable")")
                await MainActor.run { self?.publicKeyLine = line }
            } catch {
                Diagnostics.note("key setup failed: \(error)")
                await MainActor.run { self?.lastError = error.localizedDescription }
            }
        }
        // Wi-Fi ↔ cellular, or a new network: the old sockets are on the old path. Reconnect now
        // rather than waiting for them to time out.
        paths.pathUpdateHandler = { [weak self] path in
            let key = path.status == .satisfied
                ? path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.name).sorted().joined(separator: ",")
                : "none"
            Task { @MainActor in self?.networkChanged(key, satisfied: path.status == .satisfied) }
        }
        paths.start(queue: .global(qos: .utility))
        // The push relay's answers: its send token goes into the device record on every machine.
        let relay = relay
        Task { [weak self] in
            for await report in relay.reports {
                self?.relayChanged(report)
            }
        }
        Task { await relay.start() }
    }

    // MARK: - Staying connected

    /// The app came to the front: connect, and keep connections alive while it stays there.
    func becameActive() async {
        // Already in front (Face ID's sheet, launch + first .active): nothing to do.
        guard !active else { return }
        active = true
        activeSince = .now
        // The relay forgets a phone after 60 days without a signed update: check in weekly.
        Task { await relay.checkIn() }
        startWatchdog()
        await connectAll()
        keepPresence()
    }

    private func networkChanged(_ key: String, satisfied: Bool) {
        defer { pathKey = key }
        guard let old = pathKey, old != key, active else { return }
        Diagnostics.note("network changed: \(old) → \(key)")
        // Not unlocked this visit (Face ID declined): don't prompt again on every network change.
        guard satisfied, sessionKey != nil else { return }
        for host in machines.map(\.host) {
            attempts[host] = 0
            reconnect(host, after: .zero, why: "network changed")
        }
    }

    /// Every few seconds: a feed that has gone quiet is dead; close it and reconnect.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.active else { continue }
                let now = Date()
                self.now = now
                if self.viewing != nil, now.timeIntervalSince(self.macFocusReadAt) >= Self.macFocusEvery {
                    Task { await self.readMacFocus() }
                }
                for (host, link) in self.links where link == .live {
                    // A core says nothing when a machine it reaches drops: ask it now and then.
                    if now.timeIntervalSince(self.knownReadAt[host] ?? .distantPast) >= Self.knownEvery {
                        self.knownReadAt[host] = now
                        Task { await self.refreshKnown(host) }
                    }
                    if now.timeIntervalSince(self.limitsReadAt[host] ?? .distantPast) >= PlanLimits.interval {
                        Task { await self.readPlanLimits(host) }
                    }
                    // Only a connection that stayed up a while earns a fresh backoff: one that
                    // drops right after connecting keeps backing off.
                    if ReconnectPolicy.earnsFreshBackoff(connectedAt: self.connectedAt[host], now: now) { self.attempts[host] = 0 }
                    if let heard = self.lastHeard[host], ReconnectPolicy.isSilent(lastHeard: heard, now: now) {
                        self.reconnect(host, after: .zero, why: "silent for \(Int(now.timeIntervalSince(heard)))s")
                    }
                }
            }
        }
    }

    private var connectedAt: [String: Date] = [:]
    /// Why each machine last failed to connect, kept while it retries (shown in the machines menu and the empty list).
    private(set) var failures: [String: String] = [:]
    /// Machines whose failure won't fix itself (key not authorized, host key changed, SSH too
    /// old): the machines menu flags these. Any other failure (asleep, unreachable) is "away".
    private(set) var needsYou: Set<String> = []

    /// The badge's tap: try every machine that isn't live now, skipping any backoff wait.
    func retryNow() async {
        for host in machines.map(\.host) where links[host] != .live {
            attempts[host] = 0
            disconnect(host)
        }
        await connectAll()
    }

    /// Ticks with the watchdog, so ages on screen ("working 4m") move along.
    private(set) var now = Date()

    /// Drops a machine's connection and connects again after `delay`.
    private func reconnect(_ host: String, after delay: Duration, why: String) {
        guard active, machines.contains(where: { $0.host == host }) else { return }
        Diagnostics.note("reconnect \(host) in \(delay): \(why)")
        if links[host] == .live || links[host] == .connecting { disconnect(host) }
        links[host] = .connecting
        retries[host]?.cancel()
        retries[host] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.retries[host] = nil
            // Never leave it marked as connecting: connectAll skips those, so it would sit at
            // "Reconnecting…" until a tap.
            self.links[host] = .offline
            guard self.active else { return }
            await self.connectAll()
        }
    }

    /// 1, 2, 4 … 30 seconds between tries.
    private func backoff(_ host: String) -> Duration {
        let n = attempts[host, default: 0]
        attempts[host] = n + 1
        return ReconnectPolicy.backoff(attempt: n)
    }

    /// How current the list is, across all machines.
    var freshness: Freshness {
        ReconnectPolicy.freshness(hosts: machines.map(\.host), links: links, failures: failures, lastHeard: lastHeard)
    }

    var rows: [Row] {
        // By the watchdog's clock, so a snooze runs out on screen too.
        let all = boards.flatMap { host, board in
            board.items(now: now).map {
                Row(machine: host, item: $0, agent: Reach.key(address: $0.terminal.address, onCore: coreLabel(host)),
                    offlineSince: offlineSince(host: host, address: $0.terminal.address))
            }
        }
            .sorted { ($0.item.attention, $0.machine, $0.item.id) < ($1.item.attention, $1.machine, $1.item.id) }
        // Every core also lists the machines it reaches (`studio/t5x`): show each agent once, from
        // its own machine while that's connected, else from one that still reaches it.
        return Reach.dedupe(all, key: \.agent, live: { self.links[$0.machine] == .live && !$0.isOffline },
                            direct: { $0.item.terminal.machine == nil })
    }

    /// Since when the machine running `address` (as `host`'s board lists it) is offline, or nil
    /// while it's there. Either the phone can't reach `host` itself, or `host`'s core says its line
    /// to the agent's machine is down; in both cases the board holds the last snapshot.
    func offlineSince(host: String, address: String) -> Date? {
        if links[host] != .live, failures[host] != nil { return lastHeard[host] ?? .distantPast }
        guard let hop = Reach.firstHop(address) else { return nil }
        return awayVia[host]?[hop]
    }

    /// The board items for the widgets and the Live Activity: without those a connected core says
    /// are on a machine that's down. Not the phone's own failures: with no network every machine
    /// fails, and the widgets should keep the last list then, not say nothing needs you.
    func presentItems(_ host: String, _ board: AttentionBoard) -> [AttentionItem] {
        board.items.filter { item in Reach.firstHop(item.terminal.address).map { awayVia[host]?[$0] == nil } ?? true }
    }

    /// A connected machine's core name (its `hello`), or its short host name until it has said.
    func coreLabel(_ host: String) -> String {
        coreNames[host] ?? host.split(separator: ".").first.map(String.init) ?? host
    }

    var needsYouCount: Int { rows.filter { $0.item.attention == .needsYou && !$0.isOffline }.count }

    // MARK: - Machines

    func add(_ machine: MachineAddress) {
        var machine = machine
        // Re-adding a machine keeps the host key pinned for it.
        if let existing = machines.first(where: { $0.host == machine.host }), machine.hostKey == nil {
            machine.hostKey = existing.hostKey
        }
        machines.removeAll { $0.host == machine.host }
        machines.append(machine)
        save()
    }

    func remove(_ host: String) {
        disconnect(host)
        machines.removeAll { $0.host == host }
        boards[host] = nil
        links[host] = nil
        failures[host] = nil
        needsYou.remove(host)
        limitReadings[host] = nil
        limitsReadAt[host] = nil
        knownBy[host] = nil
        layoutSpaces[host] = nil
        lastHeard[host] = nil
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(machines) {
            UserDefaults.standard.set(data, forKey: Self.machinesKey)
        }
    }

    private func pin(_ host: String, _ hostKey: String) {
        guard let i = machines.firstIndex(where: { $0.host == host }), machines[i].hostKey == nil else { return }
        machines[i].hostKey = hostKey
        save()
    }

    // MARK: - Connections

    /// The unlocked SSH key, kept while the app is in front so one Face ID covers
    /// the whole visit (reconnects included). Dropped when the app goes to the background.
    private var sessionKey: [NIOSSHPrivateKey]?
    /// The connect pass running now, if any (single-flight).
    private var connectPass: Task<Void, Never>?
    /// Another connectAll was asked for while one ran: run again when it ends.
    private var connectAgain = false
    /// Face ID didn't unlock the key this visit (cancelled, or failed): nothing connects until the
    /// person asks again (the badge's "Locked", or pull to refresh).
    private(set) var locked = false
    /// Goes up each time the app goes to the background, so work started before can tell.
    private var visit = 0
    /// Which connection owns each host's feed, so an old feed ending can't tear down a newer one.
    private var generations: [String: UUID] = [:]

    /// One Face ID per visit, then a call connection and an event feed per machine.
    ///
    /// Returns once Face ID is done and every waiting machine has started connecting, not when
    /// they've connected: each machine connects on its own, so one that's asleep (a closed laptop
    /// takes `ReconnectPolicy.connectLimit` to give up) never holds up the others or a caller.
    /// A caller that needs a machine waits for that (`waitUntil`).
    ///
    /// The pass runs in its own task, so a caller that gets cancelled (a pull-to-refresh that
    /// SwiftUI drops) only stops waiting: it can't cancel the shared pass and fail every machine.
    /// A call while a pass runs asks for another round and waits for the same pass.
    func connectAll() async {
        if let pass = connectPass {
            connectAgain = true
            await pass.value
            return
        }
        // Main actor, like this call: the body can't start before connectPass is set below.
        let pass = Task { @MainActor in
            repeat {
                self.connectAgain = false
                await self.connectWaiting()
            } while self.connectAgain
            self.connectPass = nil
        }
        connectPass = pass
        await pass.value
    }

    private func connectWaiting() async {
        let waiting = machines.filter { links[$0.host] != .live && links[$0.host] != .connecting }
        guard !waiting.isEmpty else { return }
        let thisVisit = visit
        if sessionKey == nil {
            unlocking = true
            defer { unlocking = false }
            do {
                let keys = try await KeyStore.unlockedKeys(reason: "Connect to your machines")
                // The app went to the background during Face ID: don't keep the key or connect.
                guard visit == thisVisit else { return }
                sessionKey = keys
                locked = false
                // However long Face ID took, a waiting terminal's minute starts now. (Not on a
                // decline: nothing will connect, so the wait ends on its usual clock.)
                activeSince = .now
            } catch {
                Diagnostics.note("face id declined or failed: \(error)")
                // A cancel (yours, or iOS's when the app moves away) is no alarm: stay locked and
                // let the badge offer to unlock. Only a key that won't open means it's gone.
                // Cancelled because the app went to the background: nothing to say or keep.
                guard visit == thisVisit else { return }
                let failure = UnlockFailure.of(error)
                locked = true
                if let message = failure.message { lastError = message }
                return
            }
        }
        guard let key = sessionKey else { return }
        for machine in waiting {
            // Marked and owned now, before the task runs: a pass right after this doesn't start it a
            // second time, and a disconnect or a newer start in between supersedes this one.
            let generation = UUID()
            generations[machine.host] = generation
            links[machine.host] = .connecting
            Task { await self.connect(machine, keys: key, visit: thisVisit, generation: generation) }
        }
    }

    /// Waits until `ready` holds, checking as connections come up, for at most `timeout`. True if
    /// it held. Callers start connections first (`connectAll`), then wait only for what they need.
    func waitUntil(_ timeout: Duration = ReconnectPolicy.connectLimit, _ ready: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !ready() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            // Nothing is connecting or connected (Face ID declined, every machine failed): it won't come.
            guard links.values.contains(where: { $0 == .connecting || $0 == .live }) else { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return true
    }

    /// Throws away this phone's keys and makes new ones (after a Face ID change, the old ones
    /// can never be unlocked again). Every machine needs the new lines.
    func resetKey() {
        goneToBackground()
        do {
            try KeyStore.reset()
            publicKeyLine = KeyStore.publicKeyLine
        } catch {
            lastError = error.localizedDescription
        }
    }

    func goneToBackground() {
        active = false
        // The next visit asks for Face ID afresh anyway.
        locked = false
        presenceLoop?.cancel()
        presenceLoop = nil
        // Locking the phone mustn't leave the Macs thinking it's still being read (they'd stay
        // quiet for up to `Presence.ttl`): keep that one connection a moment to take the entry back,
        // in the time iOS gives a backgrounded app, then close it. If that fails the entry runs out.
        if let row = viewing.map(current), let client = calls.removeValue(forKey: row.machine) {
            let device = presenceDevice, address = row.item.terminal.address
            let time = BackgroundTime()
            Task {
                _ = try? await Deadline.run(.seconds(2), abandoned: { _ in }) {
                    try await Presence.write(device: device, entry: nil, at: address, with: client)
                }
                await client.close()
                time.end()
            }
        }
        watchdog?.cancel()
        watchdog = nil
        retries.values.forEach { $0.cancel() }
        retries = [:]
        attempts = [:]
        visit += 1
        disconnectAll()
        sessionKey = nil
    }

    private func connect(_ machine: MachineAddress, keys: [NIOSSHPrivateKey], visit thisVisit: Int, generation: UUID) async {
        let host = machine.host
        // Superseded (a disconnect, going to the background, a newer start) before this ran.
        guard generations[host] == generation, visit == thisVisit else { return }
        links[host] = .connecting
        do {
            // One SSH session carries everything (framed mode): fewer handshakes on cellular.
            let seen = SeenHostKey()
            // The whole connect has a time limit, so a machine that hangs (asleep, a black-holed
            // route) fails like any other and backs off, instead of holding up every other
            // machine's reconnect (connectAll waits for all of them). Whatever it opened is
            // closed: on failure inside, or when it finishes after the limit.
            let (client, snapshot, notes) = try await Deadline.run(ReconnectPolicy.connectLimit, abandoned: { opened in
                await opened.0.close()
            }) {
                let transport = try await SSHTransport.connect(to: machine, keys: keys) { seen.value = $0 }
                let client = FramedClient(transport: transport)
                do {
                    try Task.checkCancellation()
                    try await client.start()
                    try Task.checkCancellation()
                    let (snapshot, notes) = try await client.subscribe()
                    return (client, snapshot, notes)
                } catch {
                    await client.close()
                    throw error
                }
            }
            guard visit == thisVisit, generations[host] == generation else {
                // Still ours but the app went to the background: leave it to be connected again.
                if generations[host] == generation { links[host] = .offline }
                // Backgrounded or superseded while connecting.
                await client.close()
                return
            }
            if machine.hostKey == nil, let pinned = seen.value { pin(host, pinned) }
            calls[host] = client
            if let core = await client.hello?.core.name { coreNames[host] = core }
            Task { await self.registerForPush(on: host) }
            Task { await self.readPlanLimits(host) }
            Task { await self.refreshKnown(host) }
            Task { _ = await self.spaces(on: host) }
            var board = boards[host] ?? AttentionBoard()
            board.apply(snapshot)
            boards[host] = board
            links[host] = .live
            lastHeard[host] = Date()
            connectedAt[host] = Date()
            failures[host] = nil
            needsYou.remove(host)
            connectionEpoch[host, default: 0] += 1
            Diagnostics.note("connected to \(host): \(snapshot.terminals.count) terminals")
            feeds[host]?.cancel()
            feeds[host] = Task { [weak self] in
                for await note in notes {
                    guard let self else { return }
                    self.lastHeard[host] = Date()
                    self.boards[host]?.apply(note)
                    if self.boards[host]?.needsResubscribe == true {
                        // The feed sent something the board couldn't follow: start over.
                        self.reconnect(host, after: .zero, why: "feed out of step")
                        return
                    }
                    // Not awaited: slow lookups mustn't hold up the feed (or the watchdog's clock).
                    Task { await self.fetchUnknown(host) }
                }
                await self?.feedEnded(host, generation: generation)
            }
        } catch is CancellationError {
            // Called off, not failed: no failure to show, no backoff, no retry. (Whatever it
            // opened is closed by the deadline's work or `abandoned`.)
            if generations[host] == generation { links[host] = .offline }
            Diagnostics.note("connect to \(host) cancelled")
        } catch {
            // Whatever opened before the failure is already closed (inside the deadline's work,
            // or by `abandoned` if it finishes late): an authenticated session must not linger.
            if generations[host] == generation {
                links[host] = .failed(describe(error))
                failures[host] = describe(error)
                // A key or host-key problem won't fix itself; anything else (no network, the
                // Mac asleep) is worth another try.
                switch error {
                case SSHError.notAuthorized, SSHError.hostKeyChanged: needsYou.insert(host)
                case SSHError.noCommonAlgorithm:
                    // The Mac's OpenSSH is too old: retried, but only an update fixes it.
                    needsYou.insert(host)
                    if visit == thisVisit { reconnect(host, after: backoff(host), why: "connect failed") }
                default:
                    needsYou.remove(host)
                    if visit == thisVisit { reconnect(host, after: backoff(host), why: "connect failed") }
                }
            }
            Diagnostics.note("connect to \(host) failed: \(error)")
        }
    }

    private func feedEnded(_ host: String, generation: UUID) async {
        guard generations[host] == generation else { return }
        if let client = calls.removeValue(forKey: host) { await client.close() }
        feeds[host] = nil
        if links[host] == .live { links[host] = .offline }
        reconnect(host, after: backoff(host), why: "connection dropped")
    }

    /// Waits (up to `timeout`) for a machine's connection to be live again, for a terminal
    /// that lost its stream. Returns the new connection.
    /// Time in the background or under Face ID doesn't count: the wait runs from whichever is
    /// later, the start or the app last coming to the front (or Face ID finishing).
    func awaitClient(for host: String, newerThan epoch: Int, timeout: Duration = ReconnectPolicy.clientWait) async -> (FramedClient, Int)? {
        let started = ContinuousClock.now
        while !Task.isCancelled {
            // Face ID wasn't given: nothing will connect until the person unlocks.
            if locked && sessionKey == nil { return nil }
            if let client = calls[host], links[host] == .live, let e = connectionEpoch[host], e > epoch { return (client, e) }
            if ReconnectPolicy.clientWaitExpired(started: started, countingFrom: activeSince, now: .now,
                                                 active: active, unlocking: unlocking, timeout: timeout) { return nil }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return nil
    }

    func epoch(for host: String) -> Int { connectionEpoch[host] ?? 0 }

    private func fetchUnknown(_ host: String) async {
        guard let client = calls[host], let unknown = boards[host]?.unknown, !unknown.isEmpty else { return }
        for address in unknown {
            if let t = try? await client.callDecoding("terminal.get", ["terminal": .string(address)], as: Terminal.self) {
                boards[host]?.upsert(t)
            }
        }
    }

    func disconnect(_ host: String) {
        retries.removeValue(forKey: host)?.cancel()
        generations[host] = nil
        feeds[host]?.cancel()
        feeds[host] = nil
        if let client = calls.removeValue(forKey: host) { Task { await client.close() } }
        // Asked again on the next connection: what it said before may no longer hold.
        awayVia[host] = nil
        knownReadAt[host] = nil
        links[host] = .offline
    }

    func disconnectAll() {
        for host in Array(links.keys) { disconnect(host) }
    }

    // MARK: - Acting

    // MARK: - Push

    /// Each machine's core name (its `hello`), to find where a push's agent lives.
    private var coreNames: [String: String] = [:]
    private var pushToken: String?
    /// A terminal a notification asked to open; the list presents it.
    var openRequest: Row?
    /// Prompts put aside from the slide-in banner ("Not now"), across terminals for the visit.
    var bannerDismissed: Set<String> = []
    /// The menu each waiting prompt shows on its screen (by `Row.promptKey`), once read.
    private(set) var menus: [String: Choices] = [:]
    /// Prompts whose screen was read, menu or not: each is read once.
    private var menusRead: Set<String> = []
    /// Prompts being read now (the list and the banner can ask at once).
    private var menusReading: Set<String> = []

    /// Asks once for permission to notify, then for a push token.
    func setUpPush() async {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        Diagnostics.note("push: permission \(granted ? "granted" : "not granted")")
        if granted { UIApplication.shared.registerForRemoteNotifications() }
    }

    func pushTokenArrived(_ token: String) {
        pushToken = token
        for host in calls.keys { Task { await registerForPush(on: host) } }
        let name = UIDevice.current.name
        Task { await relay.apnsTokenArrived(token, name: name) }
    }

    /// The push relay registration (see `RelayRegistration`); its status shows in the machines menu.
    @ObservationIgnored private let relay = RelayRegistration(environment: PushEnvironment.current)
    private var relayEntry: DeviceRecord.Relay?
    private(set) var relayStatus: RelayRegistration.Status = .waiting

    private func relayChanged(_ report: RelayRegistration.Report) {
        relayStatus = report.status
        guard report.entry != relayEntry else { return }
        relayEntry = report.entry
        for host in calls.keys { Task { await registerForPush(on: host) } }
    }

    /// The Live Activity's tokens (hex), sent along in this phone's device record.
    private var activityToken: String?
    private var activityStartToken: String?

    func activityTokensChanged(update: String?, start: String?) {
        guard update != activityToken || start != activityStartToken else { return }
        activityToken = update
        activityStartToken = start
        for host in calls.keys { Task { await registerForPush(on: host) } }
        Task { await relay.activityTokenChanged(update) }
    }

    /// A connected machine's core name (its `hello`), once known.
    func coreName(for host: String) -> String? { coreNames[host] }

    /// Tells a machine's core where to push: this phone's token and its notify key, in the
    /// `herdr-mobile-devices` document. The Mac running each agent reads it from its own core,
    /// so it's also written to every machine that core reaches.
    private func registerForPush(on host: String) async {
        // No vendor ID yet (e.g. a background launch before the first unlock): wait, rather than
        // registering under a placeholder key that another phone could share.
        guard let token = pushToken, let client = calls[host], UIDevice.current.identifierForVendor != nil else { return }
        do {
            let notifyKey = try NotifyKey.ensure(accessGroup: SharedKeychain.group)
            let record = DeviceRecord(token: token, environment: PushEnvironment.current, notifyKey: notifyKey.base64EncodedString(),
                                      topic: "com.kfiducia.kelpie", name: UIDevice.current.name,
                                      updatedMs: UInt64(Date().timeIntervalSince1970 * 1000),
                                      activityToken: activityToken, activityStartToken: activityStartToken, relay: relayEntry)
            let id = Self.phoneID
            let old = Self.legacyPhoneIDs
            try await PushRegistration.register(record, deviceID: id, replacing: old, with: client)
            let machines = (try? await client.call("machine.list", [:]))?["machines"]
            var others: [String] = []
            if case .array(let list)? = machines {
                others = list.compactMap { $0["name"]?.string }
            }
            for machine in others {
                do { try await PushRegistration.register(record, deviceID: id, replacing: old, with: client, on: machine) }
                catch { Diagnostics.note("push: couldn't register on \(machine): \(error)") }
            }
            Diagnostics.note("push: registered on \(host) and \(others.count) machine(s) it reaches")
        } catch {
            Diagnostics.note("push: registration on \(host) failed: \(error)")
        }
    }

    /// A notification button or tap: find the agent, then do what was asked.
    func handle(_ action: PushAction, for message: PushMessage) async {
        // A note answers nothing; one that names no terminal just opens the app.
        if message.isNote && (action != .open || message.terminal.isEmpty) { return }
        await connectAll()
        // Only the machine this push is about: a sleeping laptop elsewhere doesn't delay an Approve.
        _ = await waitUntil { locate(message) != nil }
        guard let (host, address) = locate(message) else {
            lastError = "Couldn't find \(message.title) on your machines."
            return
        }
        switch action {
        case .open:
            if let row = rows.first(where: { $0.machine == host && $0.item.terminal.address == address }) { openRequest = row }
        case .approve, .deny, .reply:
            guard let client = calls[host] else { return }
            let asked = Asked(terminal: address, turn: message.turn, statusMs: message.statusMs, record: message.record,
                              kind: message.kind, msg: message.msg)
            let answer: Answer = switch action {
            case .approve: .approve
            case .deny: .deny
            case .reply(let text): .reply(text)
            case .open: .approve
            }
            // The banner and the list show the same dialog: answered here, their buttons go too.
            let markAnswered = {
                if let row = self.rows.first(where: { $0.machine == host && $0.item.terminal.address == address }),
                   row.item.terminal.turn == message.turn, row.item.terminal.statusMs == message.statusMs {
                    self.answered.insert(row.promptKey)
                }
            }
            do {
                try await client.answer(answer, to: asked)
                delivered.insert(asked)
                markAnswered()
                Diagnostics.note("push: answered \(address) on \(host)")
            } catch AnswerError.alreadyAnswered where delivered.contains(asked) {
                markAnswered()
            } catch AnswerError.stale {
                lastError = "That prompt changed before your answer went through. Nothing was typed."
            } catch {
                lastError = describe(error)
            }
        }
    }

    /// Whether the open app shows this push's agent where the person sees it: in the list (not
    /// folded away as parked or snoozed), from a machine heard from recently (a link that's gone
    /// quiet may be dead, and this push the only news).
    func showsInApp(_ message: PushMessage) -> Bool {
        guard let (host, address) = locate(message),
              let heard = lastHeard[host], !ReconnectPolicy.isSilent(lastHeard: heard, now: Date()) else { return false }
        return rows.contains { $0.machine == host && $0.item.terminal.address == address && !$0.item.isAside }
    }

    /// The connected machine and address that reach a push's agent: its own core, or a core
    /// that has it as `machine/tN`.

    private func locate(_ message: PushMessage) -> (String, String)? {
        // Only connected machines: a sleeping Mac's last snapshot still lists what it reached.
        if let host = coreNames.first(where: { $0.value == message.core && calls[$0.key] != nil && links[$0.key] == .live })?.key {
            return (host, message.terminal)
        }
        let remote = message.core + "/" + message.terminal
        if let host = boards.first(where: { calls[$0.key] != nil && links[$0.key] == .live && $0.value.terminals[remote] != nil })?.key {
            return (host, remote)
        }
        return nil
    }

    /// Prompts this phone has answered (`Row.promptKey`): their buttons and banner go at once,
    /// not when the agent's next status arrives. A new prompt has a new key.
    private(set) var answered: Set<String> = []
    /// Dialogs whose answer this phone sent and the core took (the claim's own key). Only these
    /// make a later "already answered" a success: a claim can also stand for a send that failed
    /// part way, where the key may never have arrived, and that should still say so.
    private var delivered: Set<Asked> = []

    func answer(_ answer: Answer, to row: Row) async {
        guard let asked = Asked(row.item), let client = calls[row.machine] else {
            lastError = "Not connected to \(row.machine)."
            return
        }
        do {
            try await client.answer(answer, to: asked)
            delivered.insert(asked)
            answered.insert(row.promptKey)
        } catch AnswerError.alreadyAnswered where delivered.contains(asked) {
            // A second tap (or the notification's button, then the banner's) on a dialog this
            // phone already answered: the first went through; nothing more is typed.
            answered.insert(row.promptKey)
        } catch AnswerError.stale {
            lastError = "That prompt changed before your answer went through. Nothing was typed."
        } catch AnswerError.menuShown {
            lastError = "It's showing a menu now: pick an option, or open the terminal to answer. Nothing was typed."
        } catch {
            lastError = describe(error)
        }
    }

    /// The options a waiting row's question offers, read off its screen the way the desktop
    /// board does: Claude Code's status only carries a one-line summary of them.
    ///
    /// None for a permission prompt (Approve/Deny answer it) and none for a permission or
    /// guard-hook dialog found under another status: its buttons would be a bare Yes/No for a
    /// command the phone doesn't show. Those are answered in the terminal.
    func menu(for row: Row) -> Choices? {
        guard row.item.blocked != nil, row.item.blocked?.status.kind != "permission",
              let menu = menus[row.promptKey], !menu.permission, !menu.guarded,
              (1...Choices.maxButtons).contains(menu.options.count) else { return nil }
        return menu
    }

    /// Reads a waiting row's screen for its menu, once per prompt. The status can arrive a
    /// moment before the menu is drawn, so an empty screen is read again a couple of times.
    func loadMenu(for row: Row) async {
        let key = row.promptKey
        guard row.item.attention == .needsYou, row.item.blocked?.status.kind != "permission",
              !menusRead.contains(key), !menusReading.contains(key) else { return }
        menusReading.insert(key)
        defer { menusReading.remove(key) }
        // Only a read that worked counts: offline, a failed read or a cancelled view leave it
        // to be read again the next time the row shows.
        for attempt in 0..<3 {
            if attempt > 0 {
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            }
            guard !Task.isCancelled, let client = calls[row.machine],
                  let text = try? await client.screen(row.item.terminal.address) else { return }
            if let menu = Choices.parse(text) {
                menus[key] = menu
                break
            }
        }
        menusRead.insert(key)
        // Forget prompts no longer on the list (keeping every row's that still is).
        if menusRead.count > 300 {
            let live = Set(rows.map(\.promptKey))
            menusRead = menusRead.intersection(live)
            menus = menus.filter { live.contains($0.key) }
        }
    }

    // MARK: - Starting sessions

    /// The desktop app's spaces on a machine (none if Herdr hasn't run there).
    /// With `machine`, the spaces of a machine `host`'s core reaches (its own `doc.get` with `on`).
    func spaces(on host: String, machine: String? = nil) async -> [Launch.Space] {
        var params: [String: JSONValue] = ["name": .string(Launch.layoutDocument)]
        if let machine { params["on"] = .string(machine) }
        guard let client = calls[host], let doc = try? await client.call("doc.get", params) else {
            // A failed read keeps what was read before.
            return machine == nil ? layoutSpaces[host] ?? [] : []
        }
        let spaces = Launch.spaces(doc)
        // Removed meanwhile: nothing to keep for it. (Another machine's spaces aren't kept here.)
        if machine == nil, machines.contains(where: { $0.host == host }) { layoutSpaces[host] = spaces }
        return spaces
    }

    /// Where a new session can start: each connected machine, and each machine one of them
    /// reaches that isn't on the phone itself (started through that one, `on`).
    var startTargets: [StartTarget] {
        let direct = machines.map(\.host).filter { links[$0] == .live }.map { StartTarget(host: $0, machine: nil) }
        let through = discoverable.flatMap { offer in offer.names.map { StartTarget(host: offer.via, machine: $0) } }
        return direct + through
    }

    /// Each machine's desktop spaces as last read (on connecting, and when the list groups by
    /// space), for naming the list's space groups (`SpaceGroups`).
    private(set) var layoutSpaces: [String: [Launch.Space]] = [:]

    /// Reads every connected machine's spaces again (a space renamed or added on the desk).
    func refreshSpaces() async {
        // All at once: one slow machine doesn't hold up the others' names.
        await withTaskGroup(of: Void.self) { group in
            for host in machines.map(\.host) where links[host] == .live {
                group.addTask { _ = await self.spaces(on: host) }
            }
        }
    }

    /// A start whose answer never came: the Mac may have started it anyway.
    enum StartError: LocalizedError {
        case mayHaveStarted(String)
        /// Asked to start on a machine through another, but it started on that other one.
        case startedElsewhere(asked: String, on: String)
        var errorDescription: String? {
            switch self {
            case .mayHaveStarted(let machine):
                "\(machine) didn't answer in time, so the session may still be starting. Check the list before starting it again."
            case .startedElsewhere(let asked, let on):
                "\(on) started it on itself rather than on \(asked) (its Herdr may be too old to start on other machines). It's in the list under \(on)."
            }
        }
    }

    /// Starts a session and returns its row, to open it at once.
    ///
    /// Each start carries its own tag (`Launch.launchLabel`). When the answer doesn't come back
    /// (a timeout, a dropped connection), the Mac may still have started it, so this looks for
    /// the tagged terminal before giving up; if it can't find it, it throws
    /// `StartError.mayHaveStarted` rather than inviting a second start.
    func start(_ program: Launch.Program, folder: String, space: Launch.Space?, on host: String, machine: String? = nil) async throws -> Row {
        guard let client = calls[host] else { throw RPCError.closed }
        // Asked before the start, so a cancelled probe isn't mistaken for an unanswered start.
        let platform = try await platform(of: host, machine: machine)
        let launch = UUID().uuidString
        let terminal: Terminal
        do {
            var params = Launch.runParams(program, folder: folder, space: space, launch: launch, platform: platform)
            // On a machine this core reaches: its terminal comes back as `machine/tN`.
            if let machine { params["on"] = .string(machine) }
            let result = try await client.call("terminal.run", params, timeout: .seconds(30))
            terminal = try result.decode(Terminal.self)
        } catch RPCError.server(let code, let message, let kind) {
            // The core answered and refused: nothing started.
            throw RPCError.server(code: code, message: message, kind: kind)
        } catch {
            Diagnostics.note("start on \(host) unanswered (\(error)): looking for launch \(launch)")
            guard let found = await findStarted(launch, on: host) else {
                throw StartError.mayHaveStarted(machine ?? host.split(separator: ".").first.map(String.init) ?? host)
            }
            terminal = found
        }
        // Started through `host` on `machine`: its address must be that machine's. A core that
        // ignored `on` would have started it on `host` itself; say so rather than pretend.
        if let machine, !terminal.address.hasPrefix(machine + "/") {
            boards[host]?.upsert(terminal)
            throw StartError.startedElsewhere(asked: machine, on: host.split(separator: ".").first.map(String.init) ?? host)
        }
        boards[host]?.upsert(terminal)
        Diagnostics.note("started \(terminal.address) on \(host)\(machine.map { " (on \($0))" } ?? "")\(space.map { " in space \($0.title)" } ?? "")")
        let item = boards[host]?.item(for: terminal) ?? AttentionBoard().item(for: terminal)
        return Row(machine: host, item: item)
    }

    /// Looks for a start's tagged terminal for a little while: in the feed's board and by asking
    /// the core (`terminal.list`), on whichever connection the machine has by then.
    private func findStarted(_ launch: String, on host: String) async -> Terminal? {
        for attempt in 0..<5 {
            if attempt > 0 {
                do { try await Task.sleep(for: .seconds(2)) } catch { return nil }
            }
            if let t = boards[host].flatMap({ Launch.started(launch, in: $0.terminals.values) }) { return t }
            if let client = calls[host], let list = try? await client.call("terminal.list", [:], timeout: .seconds(5)),
               let t = Launch.started(launch, in: Launch.terminals(inList: list)) {
                return t
            }
        }
        return nil
    }

    // MARK: - Presence

    /// The agent on screen (a terminal or the chat), for `Presence`.
    private var viewing: Row?

    /// Agents focused on a Mac someone's actively at (`MacFocus`), as last read: the slide-in
    /// banner leaves those alone. Read only while an agent is open here (the banner shows then).
    private(set) var focusedOnMacs: Set<String> = []
    private var macFocusReadAt = Date.distantPast
    private var macFocusReading = false
    static let macFocusEvery: TimeInterval = 15

    /// Reads each connected Mac's screen (`herdr-app-presence`), all at once, briefly.
    private func readMacFocus() async {
        guard !macFocusReading else { return }
        macFocusReading = true
        defer { macFocusReading = false }
        macFocusReadAt = Date()
        let asks = machines.map(\.host).filter { links[$0] == .live }.compactMap { host in
            calls[host].map { (host, coreLabel(host), $0) }
        }
        let docs = await withTaskGroup(of: (core: String, value: JSONValue?).self) { group in
            for (_, core, client) in asks {
                group.addTask {
                    let doc = try? await client.call("doc.get", ["name": .string(ShowOnMac.presenceDocument)], timeout: .seconds(2))
                    return (core, doc?["value"])
                }
            }
            var all: [(core: String, value: JSONValue?)] = []
            for await one in group { all.append(one) }
            return all
        }
        focusedOnMacs = MacFocus.focused(docs, nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
    }
    /// Each open screen (by its own token) and its agent, in the order they opened: switching
    /// between an agent's chat and terminal can show the new screen before the old one goes, so the
    /// agent stays present while any screen for it is open.
    private var openScreens: [(token: UUID, row: Row)] = []
    private var presenceLoop: Task<Void, Never>?
    private var presenceDevice: String { Self.phoneID }

    /// This phone's key in the shared `herdr-mobile-devices` and presence documents. The vendor ID
    /// alone is shared by every com.kfiducia app on the phone, so the old Herdr build would
    /// overwrite Kelpie's push record (and the other way round): prefix it with the app.
    static var phoneID: String { "kelpie-" + (UIDevice.current.identifierForVendor?.uuidString ?? "phone") }
    /// The key the old Herdr build registered this phone under. Kelpie replaces that record, so a
    /// phone with both apps gets each alert once, in Kelpie. While the old app is still opened it
    /// re-adds its record, and alerts come twice until Kelpie next connects: delete the old app.
    static var legacyPhoneIDs: [String] { UIDevice.current.identifierForVendor.map { [$0.uuidString] } ?? [] }

    /// A terminal or chat screen for `row` opened (`open`) or closed. While one is open and the app
    /// is in front, the agent's Mac is told every `Presence.refresh`, so it doesn't alert about
    /// what's being read here. The entry goes a second after the last screen for it closes.
    func viewing(_ row: Row, open: Bool, screen: UUID) {
        openScreens.removeAll { $0.token == screen }
        if open { openScreens.append((screen, row)) }
        let now = openScreens.last?.row
        // Nothing open: the next screen reads the Macs afresh rather than trusting an old set.
        if now == nil {
            focusedOnMacs = []
            macFocusReadAt = .distantPast
        }
        if let was = viewing, now.map({ !$0.same(was) }) ?? true { forgetPresence(was) }
        viewing = now
        keepPresence()
    }

    /// Removes the entry for `row` a second from now, unless it's back on screen by then.
    private func forgetPresence(_ row: Row) {
        Task {
            try? await Task.sleep(for: .seconds(1))
            if let now = self.viewing, now.same(row) { return }
            _ = await self.writePresence(row, present: false)
        }
    }

    /// (Re)starts the refresh loop for what's on screen; stops it when nothing is, or in the background.
    private func keepPresence() {
        presenceLoop?.cancel()
        presenceLoop = nil
        guard viewing != nil, active else { return }
        presenceLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let row = self.viewing, self.active else { return }
                // Not connected yet (opened during a reconnect): try again soon, not in 20 s.
                let wrote = await self.writePresence(row, present: true)
                // Closed while that write was on its way: don't leave it standing.
                if Task.isCancelled || self.viewing.map({ !$0.same(row) }) ?? true {
                    if self.viewing.map({ !$0.same(row) }) ?? true { _ = await self.writePresence(row, present: false) }
                    return
                }
                try? await Task.sleep(for: wrote ? Presence.refresh : .seconds(2))
            }
        }
    }

    /// False when there was no connection to write it on.
    private func writePresence(_ row: Row, present: Bool) async -> Bool {
        let row = current(row)
        guard let client = calls[row.machine], links[row.machine] == .live else { return false }
        let entry = present ? (name: UIDevice.current.name, untilMs: UInt64((Date().timeIntervalSince1970 + Presence.ttl) * 1000)) : nil
        do {
            try await Presence.write(device: presenceDevice, entry: entry, at: row.item.terminal.address, with: client)
        } catch {
            Diagnostics.note("presence for \(row.item.terminal.address) on \(row.machine): \(error)")
        }
        return true
    }

    // MARK: - Show on Mac

    /// The connected Macs, by name, for "Show on…" (Windows machines left out once known).
    var showableMacs: [(host: String, name: String)] {
        machines.map(\.host).filter { links[$0] == .live && platforms[$0] != .windows }
            .map { ($0, coreLabel($0)) }
    }

    /// Brings an agent's pane forward in Herdr on a Mac (`ShowOnMac`): on `chosen`, else the Mac
    /// used most recently, else the agent's own. Problems are shown (`lastError`).
    func showOnMac(_ row: Row, on chosen: String? = nil) async {
        let row = current(row)
        let agent = row.agent.isEmpty ? Reach.key(address: row.item.terminal.address, onCore: coreLabel(row.machine)) : row.agent
        let agentCore = String(agent.split(separator: "/").first ?? "")
        let own = showableMacs.first { $0.name == agentCore }?.host
        var target = chosen
        if target == nil {
            // All at once, briefly: a Mac that's just gone to sleep can still look connected.
            let asks = showableMacs.compactMap { mac in calls[mac.host].map { (mac.host, $0) } }
            let seen = await withTaskGroup(of: (host: String, lastInputMs: UInt64?).self) { group in
                for (host, client) in asks {
                    group.addTask {
                        let doc = try? await client.call("doc.get", ["name": .string(ShowOnMac.presenceDocument)], timeout: .seconds(2))
                        return (host, doc?["value"]?["last_input_ms"]?.number.map { UInt64($0) })
                    }
                }
                var all: [(host: String, lastInputMs: UInt64?)] = []
                for await one in group { all.append(one) }
                return all
            }
            target = ShowOnMac.pick(seen, nowMs: UInt64(Date().timeIntervalSince1970 * 1000), fallback: own ?? row.machine)
        }
        guard let host = target, let client = calls[host], links[host] == .live else {
            lastError = "No Mac is connected to show \(row.item.terminal.displayName) on."
            return
        }
        let name = coreLabel(host)
        guard let line = ShowOnMac.line(address: ShowOnMac.address(agent: agent, onCore: name)) else {
            lastError = "Can't show \(row.item.terminal.displayName): its address isn't one Herdr links to."
            return
        }
        do {
            let result = try await client.call("machine.exec", ["line": .string(line), "timeout": .number(10)], timeout: .seconds(15))
            if result["timed_out"] == .bool(true) {
                lastError = "\(name) didn't answer in time; Herdr there may still come forward."
                return
            }
            switch result["code"]?.number {
            // Handed to Herdr there; it focuses the pane if it knows that address.
            case 0: Diagnostics.note("showed \(agent) on \(name)")
            case 127: lastError = "\(name) isn't a Mac, so there's no Herdr window to show it in."
            default: lastError = "\(name) couldn't open Herdr: \(Discovery.execText(result, "stderr").trimmingCharacters(in: .whitespacesAndNewlines))"
            }
        } catch {
            lastError = "Couldn't reach \(name): \(describe(error))"
        }
    }

    // MARK: - Closing sessions

    /// Ends a session the way closing its tab on the desktop does (`Close`). True when it ended,
    /// so a screen showing it can go back. Errors are shown (`lastError`).
    func close(_ row: Row) async -> Bool {
        let address = row.item.terminal.address
        let name = row.item.terminal.displayName
        guard let client = calls[row.machine] else {
            lastError = "Not connected to \(row.machine), so \(name) is still running."
            return false
        }
        do {
            let result = try await client.call("terminal.kill", Close.params(address), timeout: Close.timeout)
                .decode(Terminal.self)
            // Straight off the list, before the feed's `finished` event arrives.
            boards[row.machine]?.upsert(result)
            Diagnostics.note("closed \(address) on \(row.machine): \(result.state)")
            guard Close.ended(result) else {
                lastError = "\(name) is still running: its program didn't stop when asked. Open it to see why."
                return false
            }
            return true
        } catch let error as RPCError where Close.isGone(error) {
            // Removed as it ended (a terminal started to be removed on exit), or already gone.
            boards[row.machine]?.forget(address)
            Diagnostics.note("closed \(address) on \(row.machine): gone (\(error))")
            return true
        } catch RPCError.timeout {
            lastError = "\(row.machine) didn't answer in time, so \(name) may still be closing. Check the list in a moment."
            return false
        } catch RPCError.closed {
            // The kill may have gone out before the connection dropped.
            lastError = "The connection to \(row.machine) dropped, so \(name) may or may not have closed. Check the list once it reconnects."
            return false
        } catch {
            lastError = "Couldn't close \(name): \(describe(error))"
            return false
        }
    }

    // MARK: - Plan usage

    /// Claude plan usage per account, the newest reading of any machine (`PlanLimits`).
    var planLimits: [PlanLimits.Account] { PlanLimits.merge(limitReadings.values.joined()) }
    /// What each machine's file said when last read.
    private var limitReadings: [String: [PlanLimits.Account]] = [:]
    private var limitsReadAt: [String: Date] = [:]
    private var limitsReading: Set<String> = []

    /// Reads a machine's plan usage file, the one the desktop reads (about once a minute while
    /// the app is in front, from the watchdog).
    func readPlanLimits(_ host: String) async {
        guard let client = calls[host], limitsReading.insert(host).inserted else { return }
        defer { limitsReading.remove(host) }
        limitsReadAt[host] = Date()
        // Couldn't ask (a dropped link): keep what it said before.
        guard let result = try? await client.call("machine.exec", ["line": .string(PlanLimits.readLine), "timeout": .number(10)],
                                                  timeout: .seconds(15)) else { return }
        // Removed or reconnected meanwhile: this answer is from a connection that's gone.
        guard calls[host] === client else { return }
        // No file (Claude Code's status line doesn't run there, or a Windows machine): nothing from it.
        guard result["code"]?.number == 0 else {
            limitReadings[host] = nil
            return
        }
        let name = coreNames[host] ?? host.components(separatedBy: ".").first ?? host
        limitReadings[host] = PlanLimits.readings(Discovery.execText(result, "stdout"), from: name)
    }

    // MARK: - Machine platform

    /// Each machine's platform, once its shell has said (`platform(of:)`).
    private var platforms: [String: Launch.Platform] = [:]

    /// Whether `host` is a Windows machine, so a new session starts in PowerShell rather than
    /// sh. The core doesn't say, so its shell is asked once (`Launch.platformProbe`). If it
    /// can't be asked, Unix: what every machine so far has been, and what the phone always
    /// assumed (not remembered, so the next start asks again). Throws only when cancelled.
    func platform(of host: String, machine: String? = nil) async throws -> Launch.Platform {
        let key = StartTarget(host: host, machine: machine).id
        if let known = platforms[key] { return known }
        guard let client = calls[host] else { return .unix }
        let result: JSONValue
        do {
            var params: [String: JSONValue] = ["line": .string(Launch.platformProbe), "timeout": .number(10)]
            if let machine { params["on"] = .string(machine) }
            result = try await client.call("machine.exec", params, timeout: .seconds(15))
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            Diagnostics.note("couldn't tell \(host)'s platform (\(describe(error))): assuming Unix")
            return .unix
        }
        try Task.checkCancellation()
        guard result["code"]?.number == 0 else {
            let why = result["timed_out"] == .bool(true) ? "timed out" : "exit \(result["code"]?.number.map { Int($0) } ?? -1)"
            Diagnostics.note("couldn't tell \(host)'s platform (probe \(why)): assuming Unix")
            return .unix
        }
        let platform = Launch.platform(probeOutput: Discovery.execText(result, "stdout"))
        platforms[key] = platform
        if platform == .windows { Diagnostics.note("\(host) is Windows: sessions start in PowerShell") }
        return platform
    }

    // MARK: - Finding more machines

    /// Each connected machine's `machine.list` names, as last asked (on connecting).
    private var knownBy: [String: [String]] = [:]

    /// Machines a connected core knows that this phone hasn't added, by the machine that knows
    /// them (`Discovery.unadded`): offered at the top of the list and in the machines menu.
    var discoverable: [(via: String, names: [String])] {
        let added = machines.map(\.host)
        return knownBy.keys.sorted().compactMap { via in
            guard links[via] == .live else { return nil }
            let names = Discovery.unadded(known: knownBy[via] ?? [], addedHosts: added, addedCores: Array(coreNames.values),
                                          via: via, viaCore: coreNames[via])
            return names.isEmpty ? nil : (via, names)
        }
    }

    /// Each connected machine's machines whose line is down (`Reach.away`), with since when.
    private(set) var awayVia: [String: [String: Date]] = [:]
    private var knownReadAt: [String: Date] = [:]
    /// How often a connected core is asked again which of its machines are up.
    static let knownEvery: TimeInterval = 20

    /// Asks a connected machine which machines it knows (for `discoverable`) and which of them
    /// are away (for `offlineSince`): on connecting, then every `knownEvery`.
    func refreshKnown(_ host: String) async {
        knownReadAt[host] = Date()
        guard let client = calls[host], let list = try? await client.call("machine.list", [:]),
              case .array(let entries)? = list["machines"] else { return }
        knownBy[host] = entries.compactMap { $0["name"]?.string }
        let away = Reach.away(machineList: list)
        if awayVia[host] != away { awayVia[host] = away }
    }

    /// A machine a connected core knows (its `machine.list`), and where the phone would reach it.
    struct Discovered: Identifiable, Equatable {
        var name: String
        var address: String
        var added: Bool
        var id: String { name }
    }

    /// The machines `host`'s core reaches. Suggests each one's address from the way `host`
    /// itself is reached (studio.example.ts.net → sixteen.example.ts.net).
    func discover(via host: String) async throws -> [Discovered] {
        guard let client = calls[host] else { throw RPCError.closed }
        let list = try await client.call("machine.list", [:])
        guard case .array(let entries)? = list["machines"] else { return [] }
        let suffix = Discovery.domainSuffix(of: host)
        let names = entries.compactMap { $0["name"]?.string }
        // The same rule as the offers (`discoverable`), so the list and the offer agree.
        let fresh = Set(Discovery.unadded(known: names, addedHosts: machines.map(\.host), addedCores: Array(coreNames.values),
                                          via: host, viaCore: coreNames[host]))
        return names.map { name in
            Discovered(name: name, address: name + suffix, added: !fresh.contains(name))
        }
    }

    /// Authorizes this phone on `name` through the core at `host` (the same restricted lines
    /// the setup screen shows), learns the login name and host key from it, then adds and
    /// connects to it at `address`. The host key comes over the already-trusted connection,
    /// so the first direct connection is pinned, not trusted blindly.
    func addDiscovered(_ name: String, address: String, via host: String) async throws {
        guard let client = calls[host] else { throw RPCError.closed }
        guard let lines = publicKeyLine, !lines.isEmpty else { throw RPCError.server(code: 0, message: "This phone's key isn't ready yet.") }
        let input = Discovery.restrictedLines(lines).joined(separator: "\n") + "\n"
        let result = try await client.call("machine.exec", [
            "on": .string(name), "line": .string(Discovery.authorizeScript),
            "input": .string(Data(input.utf8).base64EncodedString()), "timeout": .number(30),
        ], timeout: .seconds(45))
        let out = Discovery.execText(result, "stdout")
        let err = Discovery.execText(result, "stderr")
        guard result["code"]?.number == 0 else {
            throw RPCError.server(code: 0, message: "\(name) didn't take the key: \(err.isEmpty ? "exit \(result["code"]?.number.map { Int($0) } ?? -1)" : err)")
        }
        let facts = Discovery.facts(out)
        guard let user = facts["user"], !user.isEmpty else { throw RPCError.server(code: 0, message: "\(name) didn't say who to log in as.") }
        // The key at `address` as the trusted core's machine sees it there: with Tailscale SSH it
        // is Tailscale's, not sshd's. Asked from `host`, not from `name` itself, whose own
        // tailnet address would loop back to its sshd.
        // The scanned key is only used when it is sshd's own or clearly Tailscale SSH over the
        // tailnet (`Discovery.pin`); a different key from anywhere else is refused.
        var scan = Discovery.Scan(key: nil, tailscale: false)
        if let argv = Discovery.keyscanArgv(address),
           let r = try? await client.call("machine.exec", ["argv": .array(argv.map { .string($0) }), "timeout": .number(10)],
                                          timeout: .seconds(15)) {
            scan = Discovery.scan(stdout: Discovery.execText(r, "stdout"), stderr: Discovery.execText(r, "stderr"))
        }
        let file = facts["hostkey"]
        let hostKey: String?
        switch Discovery.pin(file: file, scan: scan, address: address) {
        case .key(let key): hostKey = key
        case .differs(let file, let scanned):
            Diagnostics.note("not adding \(name): \(address) answered with \(scanned), sshd's key is \(file)")
            throw RPCError.server(code: 0, message: "\(name)'s host key differs: \(address) answered with a key that isn't the one \(name)'s SSH server reports, and it isn't Tailscale SSH. Not adding it. Its key is authorized; check the address, or add it by hand.")
        }
        let source = hostKey == nil ? "unknown" : hostKey == file ? "sshd's\(scan.key == file ? ", same as seen at \(address)" : "")" : "Tailscale SSH's, seen at \(address)"
        Diagnostics.note("added \(name) via \(host): \(facts["added"] ?? "?") key line(s) new, host key \(source)")
        add(MachineAddress(host: address, user: user, hostKey: hostKey))
        await connectAll()
    }

    /// Finished agents' final answers, read from their transcripts (`Transcripts`).
    let transcripts = Transcripts()

    func markSeen(_ row: Row) {
        boards[row.machine]?.markSeen(row.item.id)
    }

    /// Writes a terminal's labels (`terminal.label`; an empty value removes one) and shows them
    /// at once. The core answers with the terminal, which the feed's `labels` event repeats.
    /// The marks in AgentActions.swift go through here. Errors are shown (`lastError`) unless
    /// `quietly` (a write the person didn't ask for, such as clearing unread on opening).
    @discardableResult
    func setLabels(_ changes: [String: String], on row: Row, quietly: Bool = false) async -> Bool {
        guard !changes.isEmpty else { return true }
        let address = row.item.terminal.address
        guard let client = calls[row.machine] else {
            if !quietly { lastError = "Not connected to \(row.machine)." }
            return false
        }
        boards[row.machine]?.setLabels(changes, on: address)
        do {
            let t = try await client.call("terminal.label", AgentLabels.params(address, changes)).decode(Terminal.self)
            boards[row.machine]?.upsert(t)
            return true
        } catch {
            // Not set after all: fetch what the core has rather than keep a guess.
            if let t = try? await client.callDecoding("terminal.get", ["terminal": .string(address)], as: Terminal.self) {
                boards[row.machine]?.upsert(t)
            }
            Diagnostics.note("labels on \(address) at \(row.machine) failed: \(error)")
            if !quietly { lastError = "Couldn't update \(row.item.terminal.displayName): \(describe(error))" }
            return false
        }
    }

    /// The live connection to a machine, for attaching its terminals.
    func client(for machine: String) -> FramedClient? {
        calls[machine]
    }

    private func describe(_ error: Error) -> String {
        switch error {
        case SSHError.notAuthorized: "This phone's key isn't authorized on that machine yet."
        case SSHError.hostKeyChanged: "The machine's host key changed. Remove and re-add it if that's expected."
        case RPCError.server(_, let message, _): message
        default: error.localizedDescription
        }
    }
}

/// A few seconds iOS gives a backgrounded app to finish something; ended when done or when iOS
/// says time's up, whichever comes first.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// The host key the first connection saw, handed to the second synchronously.
private final class SeenHostKey: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: String?
    var value: String? {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
