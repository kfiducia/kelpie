import Foundation
import HerdrKit
import Network
import NIOSSH
import Observation
import UIKit
import UserNotifications

/// Where a model keeps its settings: the app's own, or for the demo a throwaway store, so nothing
/// the demo does (or reads) touches the real ones. Each model fixes its store when it is built
/// (`AppModel.defaults`) and never looks again, so a real model working during the demo, or a demo
/// model saving late after it, can't land in the other's store. `building` only chooses the store
/// for a model under construction, and is the app's own except inside `AppModel.makeDemo`.
enum ModelDefaults {
    nonisolated(unsafe) private(set) static var building: UserDefaults = .standard
    static let demoSuite = "kelpie.demo"

    /// An empty throwaway store. There is no fallback to the real one: if it can't be made, the
    /// demo doesn't run.
    static func freshDemoStore() -> UserDefaults {
        guard let suite = UserDefaults(suiteName: demoSuite) else { fatalError("the demo's settings store can't be made") }
        suite.removePersistentDomain(forName: demoSuite)
        return suite
    }

    /// Builds with `store` as the store of whatever model is made inside.
    static func building<T>(with store: UserDefaults, _ make: () -> T) -> T {
        building = store
        defer { building = .standard }
        return make()
    }

    /// Deletes the demo's settings (leaving the demo).
    static func clearDemo() {
        UserDefaults(suiteName: demoSuite)?.removePersistentDomain(forName: demoSuite)
    }
}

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

    /// One prompt: the agent, its turn and which dialog, down to its message. A new prompt gets
    /// a new key. An ask (no blocked dialog) keys on when it asked.
    var promptKey: String { PromptsSeen.promptKey(agent: agentKey, item: item) }

    /// The same prompt for "seen" (`PromptsSeen.key`): without the status time, so an agent
    /// republishing its status doesn't bring a seen prompt back to the banner. (`promptKey`
    /// keeps the time: answering checks the exact dialog.)
    var seenKey: String { PromptsSeen.key(agent: agentKey, item: item) }
}

/// One machine's connection (HerdrKit's `LinkState`; `Freshness` is HerdrKit's too).
typealias Link = LinkState

@MainActor @Observable
final class AppModel {
    /// This model's settings store, fixed when it is built (first, so the properties below that
    /// read their saved values at construction see the same one).
    @ObservationIgnored let defaults: UserDefaults = ModelDefaults.building
    private(set) var machines: [MachineAddress] = []
    private(set) var boards: [String: AttentionBoard] = [:] {
        // A prompt that stopped waiting leaves the seen set at once (`PromptsSeen.prune`).
        didSet { prunePromptsSeen() }
    }
    private(set) var links: [String: Link] = [:] {
        // Only live lists judge the seen prompts: a link coming or going changes which.
        didSet { prunePromptsSeen() }
    }
    var lastError: String?
    var publicKeyLine: String?

    /// The QR pairing in progress, if any (PairingFlow.swift). Owned here, not by a view, so going
    /// to the background (or into the demo) cancels it and clears the seed.
    var pairing: PairingState? {
        // The code shown must stay on screen: the shortest auto-lock is 30 s, the machine waits
        // 90 s, and locking the phone would background the app and cancel the pairing.
        didSet { UIApplication.shared.isIdleTimerDisabled = pairing?.showsCode == true }
    }
    @ObservationIgnored var pairingTask: Task<Void, Never>?
    /// This phone's key can never be opened again (Face ID re-enrolled): pairing must not enroll it.
    /// Kept across launches (like `keyFailureStreak`), so a phone with no machines to unlock for
    /// still refuses before a pairing reaches a machine. Cleared by a new key or a key that opens.
    private(set) var keyLost = UserDefaults.standard.bool(forKey: "keyLost") {
        didSet { UserDefaults.standard.set(keyLost, forKey: "keyLost") }
    }
    /// Each machine's last connect error, for saying precisely why a first login after pairing failed.
    @ObservationIgnored private(set) var connectErrors: [String: Error] = [:]
    /// Core id by host, for `PairingPlan`.
    var coreIDsByHost: [String: String] { knownCoreIDs }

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
    /// Wall-clock times for missed-push self-repair (`PushRepair`): when the app last went to the
    /// background (kept across launches, since a killed app was away from then on; nil only before
    /// the first time, when nothing counts as missed), and when it came back to the front this visit.
    private var awayFromMs: UInt64? {
        get { (defaults.object(forKey: "pushRepair.awayFromMs") as? NSNumber)?.uint64Value }
        set { defaults.set(newValue.map { NSNumber(value: $0) }, forKey: "pushRepair.awayFromMs") }
    }
    private var backAtMs = UInt64(Date().timeIntervalSince1970 * 1000)
    /// Face ID is up: a terminal's wait for its machine doesn't run down meanwhile.
    private var unlocking = false
    private var watchdog: Task<Void, Never>?
    private let paths = NWPathMonitor()
    private var pathKey: String?
    /// Bumped whenever a machine gets a new connection, so open terminals re-attach.
    private(set) var connectionEpoch: [String: Int] = [:]

    /// A demo model runs against canned data only (`Demo`): no keys, no relay, no push, no
    /// widgets, and settings in a throwaway store. It can't be made by accident: the app builds
    /// one only from "Try the demo" or the launch switch.
    let isDemo: Bool

    /// The demo model. Its settings go to a throwaway store, apart from the real ones, fixed for the
    /// model's whole life (`defaults`); leaving the demo deletes it (`ModelDefaults.clearDemo`).
    static func makeDemo() -> AppModel {
        ModelDefaults.building(with: ModelDefaults.freshDemoStore()) { AppModel(demo: true) }
    }

    init(demo: Bool = false) {
        isDemo = demo
        if demo {
            machines = Demo.machines
            publicKeyLine = Demo.publicKeyLine
            Diagnostics.note("model init: demo")
            return
        }
        if let data = defaults.data(forKey: Self.machinesKey),
           let saved = try? JSONDecoder().decode([MachineAddress].self, from: data) {
            machines = saved
        }
        Diagnostics.note("model init, \(machines.count) machine(s)")
        // Before anything can register, queue or cancel a revoke: what was kept by name before core
        // ids moves onto them, here and in the relay registration (tokens and revoke lists together).
        let mapping = keyMigration()
        adoptKeys(mapping)
        RelayRegistration.adoptAtLaunch(mapping, environment: PushEnvironment.current)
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
        if let relay {
            Task { [weak self] in
                for await report in relay.reports {
                    self?.relayChanged(report)
                }
            }
            Task { await relay.start() }
        }
    }

    // MARK: - Staying connected

    /// The app came to the front: connect, and keep connections alive while it stays there.
    func becameActive() async {
        // Already in front (Face ID's sheet, launch + first .active): nothing to do, unless a pass
        // skipped Face ID while the app was covered (the first-launch notification alert, Control
        // Center): the scene is back, so ask now.
        guard !active else {
            switch gate.sceneBecameActive(unlocked: sessionKey != nil) {
            case .askNow: await connectAll()
            case .show(let message): lastError = message
            case .nothing: break
            }
            return
        }
        active = true
        activeSince = .now
        backAtMs = UInt64(Date().timeIntervalSince1970 * 1000)
        // The relay forgets a phone after 60 days without a signed update: check in weekly.
        Task { await relay?.checkIn() }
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
        // Added back under an address it had before: it's no longer a removed machine. (A new
        // address is caught on connect, when its core says its name.)
        if let core = knownCores[machine.host] { forgetRemoval(of: core, connectingID: knownCoreIDs[machine.host], host: machine.host) }
        save()
    }

    /// Takes this phone's records out of removed Mac `key`'s devices document through `via`'s
    /// connection, if `via` reaches it. True when it did (or there was nothing there).
    private func unregister(_ ids: [String], from key: String, via: String) async -> Bool {
        guard let client = calls[via], let list = try? await client.call("machine.list", [:]) else { return false }
        // Another hub may have learned its id meanwhile (`attachID`): go by the current key.
        return await deleteRecord(ids, of: currentKey(key), entries: Unlink.entries(machineList: list), client: client, via: via)
    }

    /// What holds up deleting each removed Mac's record ("studio's entry mini2"), by its key, for
    /// the menu.
    private var recordBlockers: [String: String] = [:]

    /// Takes this phone's record out of removed Mac `key` through `via`'s confirmed entries for it
    /// (`Unlink.recordPlan`: id or address match), found the same way unlinking finds it. True when
    /// one of them succeeded. Unconfirmed look-alikes are never touched, and never count. A Mac
    /// removed with no known id gets the id its confirmed entry there says.
    private func deleteRecord(_ ids: [String], of key: String, entries: [Unlink.Entry], client: FramedClient, via: String) async -> Bool {
        // The full identity even if another hub moved it onto its id since this was queued.
        var key = currentKey(key)
        if let learned = Unlink.learnedID(entries, removedIdentity(key)) { key = attachID(learned, toRemoved: key) }
        let who = removedIdentity(key)
        let core = who.core
        let plan = Unlink.recordPlan(entries, who)
        if plan.unsure {
            recordBlockers[key] = "\(coreLabel(via)) (couldn't be sure which entry is \(core) there)"
            Diagnostics.note("push: couldn't be sure which entry is \(core) on \(via); not deleting its record there")
        }
        guard !plan.names.isEmpty else { return false }
        var results: [(name: String, ok: Bool)] = []
        for name in plan.names {
            do {
                let gone = try await PushRegistration.unregister(deviceIDs: ids, with: client, on: name)
                if gone { Diagnostics.note("push: removed this phone's record from \(core) (\(name)) via \(via)") }
                results.append((name, true))
            } catch {
                results.append((name, false))
                Diagnostics.note("push: couldn't remove this phone's record from \(core) (\(name)) via \(via): \(error)")
            }
        }
        let (deleted, blocking) = Unlink.recordDeleted(results)
        if deleted {
            recordBlockers[key] = nil
        } else if !blocking.isEmpty {
            recordBlockers[key] = "\(coreLabel(via))'s entry \(Unlink.list(blocking))"
        }
        return deleted
    }

    /// Forgets a machine, and stops it pushing to this phone:
    /// - its core name (as its `hello` last said it; never guessed) is remembered as removed;
    /// - connected now: this phone's records come out of that machine's `herdr-mobile-devices`
    ///   document, after any registration running on that connection, before it closes;
    /// - and through every other connected machine that reaches it (`doc.set` with `on`); later
    ///   registrations through any machine take the record out there instead of writing to it.
    ///   Not reached at all: said in Diagnostics and the machines menu (`unreachedRemoved`), since
    ///   a Mac that pushes straight to APNs keeps the APNs token and notify key until reached;
    /// - its own relay send token is revoked at the relay (and the original one older builds gave
    ///   every Mac); the other Macs keep theirs, nothing else is re-registered.
    /// - `unlink`: the offer the person confirmed (opt-in, see `unlinkOffer`). Each of its Macs
    ///   forgets it in Herdr (`machine.rm`) once this phone's record on it is deleted, best-effort,
    ///   kept across launches until done, never holding up the removal.
    /// The phone's key line stays in that Mac's ~/.ssh/authorized_keys (restricted to `hc connect`);
    /// the phone doesn't edit it. Removing it is done on the Mac.
    ///
    /// All of it is kept by the Mac's key (`MacKey`): its core id where known, so another Mac with
    /// the same name is a separate Mac throughout; by name only when its id was never learned.
    func remove(_ host: String, unlink: Unlink.Offer? = nil) {
        // Take the live connection out first, so `disconnect` doesn't close it under the unregister.
        // A registration queued or running on it stops before its next write (`currentRecord`).
        let client = calls.removeValue(forKey: host)
        Diagnostics.clearRefusals()
        let inFlight = pushWork.removeValue(forKey: host)
        inFlight?.cancel()
        let remaining = machines.map(\.host).filter { $0 != host }
        let decision = Unpair.coreDecision(removing: host, knownCores: knownCores, knownIDs: knownCoreIDs, remaining: remaining)
        // Another Mac going by its name (on the phone or a hub) may carry a token kept under that
        // name: then that token isn't touched here.
        var shared = false
        if case .remove(let core) = decision {
            let who = Unlink.Identity(core: core, id: knownCoreIDs[host], address: host)
            let others = remaining.compactMap { h in (coreNames[h] ?? knownCores[h]).map { (name: $0, id: knownCoreIDs[h]) } }
            let lists = hubLists()
            shared = Unpair.nameShared(by: who, remaining: others, hubs: remaining.compactMap { lists[$0] })
        }
        // The relay revoke depends only on what the phone knows, never on reaching any Mac.
        let plan = Unpair.removalPlan(removing: host, knownCores: knownCores, knownIDs: knownCoreIDs, remaining: remaining,
                                      connected: client != nil, sharedName: shared)
        let coreID = knownCoreIDs[host]
        knownCores[host] = nil
        knownCoreIDs[host] = nil
        reachedVia[host] = nil
        // Unlinks waiting to run on this Mac can't any more.
        dropUnlinkTargets(via: host)
        var removedWho: Unlink.Identity?
        switch decision {
        case .remove(let core):
            // How other Macs' lists are searched for it (record cleanup and unlinking alike), and
            // the key all its removal state is kept under.
            // What its revoke was queued under (cancelled exactly so if it's added back), and a
            // shared name token left live (said in the menu).
            var who = Unlink.Identity(core: core, id: coreID, address: host,
                                      aliases: plan.aliases.isEmpty ? nil : plan.aliases.values.sorted(), sharedToken: plan.sharedName,
                                      removal: UUID().uuidString)
            // The unlink the person confirmed, if it's this Mac (its id may have been learned, or
            // lost, while the dialog was open): one identity, with what either knew.
            let confirmed = unlink.map { who.confirms($0.who) } ?? false
            if confirmed, let unlink { who = who.merged(with: unlink.who) }
            // An id only the dialog knew: the revoke still goes under the key the plan used.
            let extra = plan.revoke.filter { $0 != who.key }
            if !extra.isEmpty { who.aliases = Array(Set((who.aliases ?? []) + extra)).sorted() }
            removedWho = who
            let key = who.key
            // Never dropped by age: a forgotten removed Mac would be registered on again by a hub.
            removedMacs.removeAll { $0.key == key }
            removedMacs.append(who)
            if let unlink {
                if confirmed {
                    var offer = unlink
                    offer.who = who
                    confirmUnlink(offer)
                } else {
                    reportUnlink("Didn't unlink \(unlink.core): this phone knows the removed Mac as \(core) now; unlink it in Herdr.")
                }
            }
            if !unreachedRemoved.contains(key) { unreachedRemoved.append(key) }
            // A removed Mac no longer holds up retiring the original token (if it holds that one,
            // the sooner it goes the better), under its key or the name its token moves from.
            if let name = plan.sharedName {
                Diagnostics.note("push relay: another Mac also goes by \(name), so a send token kept under that name from before " +
                                 "core ids may be in its record too; it isn't revoked now, the orphan check retires it once nothing uses it")
            }
            for k in [key] + plan.aliases.values {
                ownTokenWritten.remove(k)
                recordKeysWritten.remove(k)
                legacyHolders.remove(k)
                orphanAbsences[k] = nil
            }
        case .stillListed(let core, let sure):
            if sure {
                Diagnostics.note("push: \(core) is still on this phone under another address; keeping its record and send token")
            } else {
                // One of their core ids isn't known: it can't be told from another Mac named so.
                let notice = Unpair.unsureLine(core)
                removalNotice = notice
                Diagnostics.note("push: " + notice)
            }
            if unlink != nil { reportUnlink("Didn't start unlinking \(core): it's still on this phone under another address.") }
        case .unknown:
            if let unlink { reportUnlink("Didn't start unlinking \(unlink.core): this phone doesn't know which Mac it was any more.") }
            // It never connected, so it never got a send token of its own.
            Diagnostics.note("push: never learned \(host)'s core name; can't find its record of this phone (if any) to remove")
        }
        if !plan.revoke.isEmpty {
            // Talks to the relay alone: never waits on this Mac or any other, and is retried until
            // the relay confirms (see RelayRegistration.revokePending).
            let keys = plan.revoke
            let aliases = plan.aliases
            let removedKey = removedWho?.key
            let removal = removedWho?.removal
            Task {
                let queued = await relay?.revokeTokens(for: keys, aliases: aliases) ?? []
                // Only the aliases a revoke was really queued under are cancelled if it comes back.
                if let removedKey, let removal { self.recordQueuedAliases(queued, for: removedKey, removal: removal) }
            }
        }
        let ids = Self.pushIDs
        Task { @MainActor in
            var reached = false
            if let client {
                // After whatever registration was running on this connection, so it can't put the
                // record back.
                _ = await inFlight?.value
                if plan.deleteRecord {
                    do {
                        let gone = try await PushRegistration.unregister(deviceIDs: ids, with: client)
                        reached = true
                        Diagnostics.note("push: removed this phone's record from \(host)" + (gone ? "" : " (there was none)"))
                    } catch {
                        Diagnostics.note("push: couldn't remove this phone's record from \(host): \(error)")
                    }
                }
                await client.close()
            }
            guard let who = removedWho else { return }
            let core = who.core
            // Also through every machine still connected that reaches it, each in its own queue.
            let via = calls.keys.map { other in enqueuePush(other) { await self.unregister(ids, from: who.key, via: other) } }
            for task in via {
                if await task.value { reached = true }
            }
            if reached {
                removedMachineReached(who.key)
            } else {
                Diagnostics.note("push: couldn't reach \(core) to delete its record. It can still push through the relay until the relay " +
                                 "confirms its own token is revoked (or, if it only had the shared token, until that's retired); the machines " +
                                 "menu shows which. If it pushes straight to APNs (push.json) it can keep doing so until a machine on this phone reaches it")
            }
        }
        disconnect(host)
        machines.removeAll { $0.host == host }
        if plan.revokeLegacy {
            // No Mac left: the shared token serves nobody (and the every-Mac check can't pass).
            Task { await relay?.revokeLegacy() }
        } else if plan.recheckLegacy, let other = calls.keys.sorted().first {
            // With this Mac gone, every remaining one may now have its own token: a registration
            // pass on a connected one re-checks whether the shared token can be retired (a removed
            // Mac holding only that one can push with it until then). With none connected, the
            // next connect's pass does it.
            schedulePushRegistration(on: other)
        }
        // Not live and not listed first: dropping the board re-judges the seen prompts, and a
        // machine still counted as live with no list would make all its prompts look gone.
        listedThisVisit.remove(host)
        links[host] = nil
        boards[host] = nil
        failures[host] = nil
        needsYou.remove(host)
        limitReadings[host] = nil
        limitsReadAt[host] = nil
        knownBy[host] = nil
        listedBy[host] = nil
        savedLists[host] = nil
        registrationSkipped[host] = nil
        statusVia[host] = nil
        removedRecheck.removeValue(forKey: host)?.cancel()
        prunePushStatus()
        layoutSpaces[host] = nil
        lastHeard[host] = nil
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(machines) {
            defaults.set(data, forKey: Self.machinesKey)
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
    /// A pass skipped Face ID because the app was covered or still coming forward, or iOS (not
    /// the person) cancelled the prompt while the app wasn't active: the next `.active` asks (if it
    /// was already active, the pass asks again straight away instead). At most once a visit
    /// (`UnlockGate.reaskedThisVisit`), so something that keeps cancelling the prompt (a call banner) can't
    /// turn the sheet's own inactive → active into a loop of prompts; after that, the badge.
    /// The decisions live in HerdrKit (`UnlockGate`, tested there); this only reports and obeys.
    private var gate = UnlockGate()
    /// Visits in a row where the key wouldn't open for a passing reason; kept across launches so a
    /// key that keeps failing is eventually said so (`KeyFailureTally`). Only the count is stored.
    private var keyFailures = KeyFailureTally(count: UserDefaults.standard.integer(forKey: "keyFailureStreak"))
    private func saveKeyFailures() { UserDefaults.standard.set(keyFailures.count, forKey: "keyFailureStreak") }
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
        if isDemo {
            // No key and no Face ID: the demo's pipe takes none.
            sessionKey = []
        } else if sessionKey == nil {
            // Face ID only when the prompt would actually be seen. iOS refuses it to an app that
            // isn't frontmost, so a pass started by a reconnect timer, a widget's agent link or a
            // push used to spend its one Face ID on that refusal; a resume still coming up got the
            // worse answer (an enclave that honoured a session that wasn't really there, reported
            // back as a lost key). Locked, so the badge offers it and waiters stop waiting; and if
            // the app is only covered (an alert, Control Center, a call) rather than away, the
            // scene coming back to `.active` asks then (`becameActive`).
            guard await frontmost() else {
                Diagnostics.note("face id skipped: the app isn't frontmost")
                guard visit == thisVisit else { return }
                locked = true
                gate.skippedNotFrontmost()
                return
            }
            gate.promptStarting()
            unlocking = true
            defer { unlocking = false }
            do {
                let keys = try await KeyStore.unlockedKeys(reason: "Connect to your machines") { await self.frontmost() }
                // The app went to the background during Face ID: don't keep the key or connect.
                guard visit == thisVisit else { return }
                sessionKey = keys
                locked = false
                keyLost = false
                keyFailures.opened()
                saveKeyFailures()
                // However long Face ID took, a waiting terminal's minute starts now. (Not on a
                // decline: nothing will connect, so the wait ends on its usual clock.)
                activeSince = .now
            } catch {
                Diagnostics.note("face id declined or failed: \(error)")
                // A cancel (yours, or iOS's when the app moves away) is no alarm: stay locked and
                // let the badge offer to unlock. Only a key that won't open means it's gone.
                // Cancelled because the app went to the background: nothing to say or keep.
                guard visit == thisVisit else { return }
                var reported = error
                if let opening = error as? KeyOpenFailure, !opening.lost {
                    reported = keyFailures.failed(opening, visit: thisVisit)
                    saveKeyFailures()
                }
                let failure = UnlockFailure.of(reported)
                if case .keyLost = failure { keyLost = true }
                locked = true
                let outcome = gate.promptFailed(
                    error, message: failure.message,
                    appActive: UIApplication.shared.applicationState == .active)
                if outcome.askAgainNow { connectAgain = true }
                if let message = outcome.show { lastError = message }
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

    /// Will iOS put the Face ID prompt up? It refuses an app that isn't frontmost, and a resume has
    /// only just finished by the time a widget's agent link or the Live Activity starts a pass, so
    /// this waits a beat rather than assuming. A second at most, then the pass is dropped and the
    /// model locked: `becameActive` asks again when the scene comes back to `.active`.
    private func frontmost() async -> Bool {
        var waited = 0
        while UIApplication.shared.applicationState != .active, waited < 10 {
            waited += 1
            try? await Task.sleep(for: .milliseconds(100))
        }
        return UIApplication.shared.applicationState == .active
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
        guard !isDemo else { return }
        goneToBackground()
        do {
            try KeyStore.reset()
            Diagnostics.clearRefusals()
            publicKeyLine = KeyStore.publicKeyLine
            keyLost = false
            // A new key starts with a clean record: the old key's failures say nothing about it.
            keyFailures.opened()
            saveKeyFailures()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Stops everything and forgets the key, as going to the background does, but only that: safe on a
    /// model already paused (the time it went away is kept). The real model is held this way while the
    /// demo runs, whatever woke it.
    func ensurePaused() {
        if active { goneToBackground(); return }
        cancelPairing(because: .leftScreen)
        visit += 1
        disconnectAll()
        sessionKey = nil
    }

    func goneToBackground() {
        active = false
        // The same rule as the session key: a pairing never outlives the visit, and its seed goes.
        cancelPairing(because: .leftScreen)
        awayFromMs = UInt64(Date().timeIntervalSince1970 * 1000)
        // The next visit asks for Face ID afresh anyway.
        locked = false
        gate.wentToBackground()
        listedThisVisit = []
        failedThisVisit = []
        presenceLoop?.cancel()
        presenceLoop = nil
        // Locking the phone mustn't leave the Macs thinking it's still being read (they'd stay
        // quiet for up to `Presence.ttl`): keep that one connection a moment to take the entry back,
        // in the time iOS gives a backgrounded app, then close it. If that fails the entry runs out.
        if let row = viewing.map(current), let client = calls.removeValue(forKey: row.machine) {
            reachedVia[row.machine] = nil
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
                let transport: any ByteTransport
                if self.isDemo {
                    // A demo model reaches only the demo's own machines, and only through the canned pipe.
                    guard Demo.owns(machine) else { throw SSHError.notAuthorized }
                    // Briefly "connecting", as a real connect is.
                    try? await Task.sleep(for: .milliseconds(400))
                    transport = DemoTransport(machine)
                } else {
                    guard !Demo.owns(machine) else { throw SSHError.notAuthorized }
                    transport = try await SSHTransport.connect(to: machine, keys: keys) { seen.value = $0 }
                }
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
            // Read before the checks below: no suspension between them and storing the client, so a
            // remove() can't land in between and be undone by this connection.
            let coreName = await client.hello?.core.name
            let coreID = await client.hello?.core.id
            guard visit == thisVisit, generations[host] == generation, machines.contains(where: { $0.host == host }) else {
                // Still ours but the app went to the background: leave it to be connected again.
                if generations[host] == generation { links[host] = .offline }
                // Backgrounded or superseded while connecting.
                await client.close()
                return
            }
            if machine.hostKey == nil, let pinned = seen.value { pin(host, pinned) }
            calls[host] = client
            awayReadThisConnect.remove(host)
            // The id first: the name's bookkeeping (removals called off, token keys) goes by it.
            if let realID = MacKey.realID(coreID) {
                if knownCoreIDs[host] != realID { knownCoreIDs[host] = realID }
            } else if coreName != nil, knownCoreIDs[host] != nil {
                // A hello with no id: whatever answers here now (maybe another Mac at this
                // address) never inherits the id, token key or removal of the one before.
                knownCoreIDs[host] = nil
            }
            if let coreName { noteCoreName(coreName, id: coreID, for: host) }
            schedulePushRegistration(on: host)
            scheduleRemovedCleanup(via: host)
            // Confirmed unlinks due on this Mac, after the cleanup above.
            scheduleUnlinks(via: host)
            Task { await self.readPlanLimits(host) }
            Task { await self.refreshKnown(host) }
            Task { _ = await self.spaces(on: host) }
            var board = boards[host] ?? AttentionBoard()
            board.apply(snapshot)
            boards[host] = board
            checkMissedAlerts(host, board)
            links[host] = .live
            lastHeard[host] = Date()
            connectedAt[host] = Date()
            failures[host] = nil
            connectErrors[host] = nil
            needsYou.remove(host)
            // After the link is live, so the list it's judged against is the one shown from now on.
            if listedThisVisit.insert(host).inserted { promptsWaitingAtLoad(host, board) }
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
                connectErrors[host] = error
                failedThisVisit.insert(host)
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
        awayReadThisConnect.remove(host)
        reachedVia[host] = nil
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
        reachedVia[host] = nil
        awayVia[host] = nil
        awayReadThisConnect.remove(host)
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
    /// Macs removed from this phone (see `remove`), each kept under its key (`Identity.key`: its
    /// core id where known, else its name): registering through another machine skips them, and
    /// takes this phone's record out there instead. One leaves the list when it's connected
    /// directly again (it was added back): by its id, or by name when either id isn't known.
    /// Oldest first, never capped (a handful): dropping one would let a hub register this phone on
    /// that removed Mac again.
    private var removedMacs: [Unlink.Identity] = AppModel.loadRemovedMacs() {
        didSet { saveRemovedMacs(removedMacs) }
    }
    private var removedKeys: Set<String> { Set(removedMacs.map(\.key)) }
    private static let removedMacsKey = "push.removedMacs.v2"
    /// Where removed Macs were kept before ids: core names, and what was known of each by name.
    private static let removedCoresKey = "push.removedCores.v1"
    private static let removedIdentitiesKey = "unlink.removedIdentities.v1"

    private func saveRemovedMacs(_ list: [Unlink.Identity]) {
        defaults.set(try? JSONEncoder().encode(list), forKey: Self.removedMacsKey)
    }

    /// The removed Macs; on the first launch of this build, those stored by name before it
    /// (`Unlink.migrateRemoved`: nothing dropped), saved under the new key at once.
    /// Only when the new key is absent: if it's there but unreadable, the older data is used for
    /// this launch but never written over it.
    private static func loadRemovedMacs() -> [Unlink.Identity] {
        let defaults = ModelDefaults.building
        if let data = defaults.data(forKey: removedMacsKey) {
            if let list = try? JSONDecoder().decode([Unlink.Identity].self, from: data) { return list }
            Diagnostics.note("push: couldn't read the removed Macs; using the list from before core ids for now")
            return legacyRemovedMacs()
        }
        let migrated = legacyRemovedMacs()
        defaults.set(try? JSONEncoder().encode(migrated), forKey: Self.removedMacsKey)
        return migrated
    }

    private static func legacyRemovedMacs() -> [Unlink.Identity] {
        let defaults = ModelDefaults.building
        let identities = defaults.data(forKey: removedIdentitiesKey)
            .flatMap { try? JSONDecoder().decode([String: Unlink.Identity].self, from: $0) } ?? [:]
        return Unlink.migrateRemoved(cores: defaults.stringArray(forKey: removedCoresKey) ?? [], identities: identities)
    }

    /// Removed machines whose devices document still holds this phone's record, as far as the
    /// phone knows (by key): nothing that reaches them has been connected since. A Mac that pushes
    /// straight to APNs (its own push.json) can still push to this phone from there until it's reached.
    private(set) var unreachedRemoved: [String] = AppModel.loadKeys(AppModel.unreachedRemovedKey, legacy: "push.unreachedRemoved.v1") {
        didSet { defaults.set(unreachedRemoved, forKey: Self.unreachedRemovedKey) }
    }
    private static let unreachedRemovedKey = "push.unreachedRemoved.v2"

    /// A list of removed Macs' keys; on the first launch of this build, the core names stored
    /// before it, as keys (saved under the new key at once).
    private static func loadKeys(_ key: String, legacy: String) -> [String] {
        let defaults = ModelDefaults.building
        if let keys = defaults.stringArray(forKey: key) { return keys }
        let keys = Unlink.migrateKeys(defaults.stringArray(forKey: legacy) ?? [], removed: legacyRemovedMacs())
        // Only when the new key is absent: an unreadable newer list is never written over.
        if defaults.object(forKey: key) == nil { defaults.set(keys, forKey: key) }
        return keys
    }

    /// A removed Mac's identity, by key; for one stored only by name, its core name alone.
    private func removedIdentity(_ key: String) -> Unlink.Identity {
        removedMacs.first { $0.key == key } ?? Unlink.Identity(core: key)
    }

    /// What a key is called in text: a removed Mac's or a connected Mac's name, or a hub's.
    private func displayName(_ key: String) -> String {
        if let who = removedMacs.first(where: { $0.key == key }) { return who.core }
        if let host = machines.first(where: { tokenKey($0.host) == key })?.host { return coreLabel(host) }
        for entries in listedBy.values {
            if let e = entries.first(where: { Unlink.key($0) == key }) { return e.host.isEmpty ? e.name : e.host }
        }
        return MacKey.isIDKey(key) ? "a removed Mac" : key
    }

    /// Keys a removed Mac's key was replaced by this launch (an id learned since), so work that
    /// started under the old one still finds it.
    private var renamedKeys: [String: String] = [:]

    /// A removed Mac kept by name turned out to have core id `id` (confirmed on a hub): its state
    /// moves onto its id key, so another Mac sharing its name stops being blocked by it. Returns the
    /// new key. The relay's lists follow at the next registration (`keyMigration`).
    private func attachID(_ id: String, toRemoved key: String) -> String {
        guard let index = removedMacs.firstIndex(where: { $0.key == key }) else { return key }
        var who = removedMacs[index]
        who.id = id
        let new = who.key
        guard new != key else { return key }
        if removedMacs.contains(where: { $0.key == new }) {
            // Already removed under its id (the same Mac twice): one entry is enough.
            removedMacs.remove(at: index)
        } else {
            removedMacs[index] = who
        }
        let map = [key: new]
        unreachedRemoved = MacKey.rekey(unreachedRemoved, map)
        if let pending = pendingUnlinks.removeValue(forKey: key) {
            var moved = pending
            moved.who.id = id
            pendingUnlinks[new] = pendingUnlinks[new].map { Unlink.merge($0, moved) } ?? moved
        }
        recordBlockers = MacKey.rekey(recordBlockers, map)
        renamedKeys[key] = new
        // Its revoke went under the old key: adding it back cancels that too.
        if let i = removedMacs.firstIndex(where: { $0.key == new }) {
            var aliases = removedMacs[i].aliases ?? []
            if !aliases.contains(key) { aliases.append(key) }
            removedMacs[i].aliases = aliases
        }
        Diagnostics.note("push: learned the core id of removed \(who.core) from a hub; it's kept by id now")
        return new
    }

    private func currentKey(_ key: String) -> String {
        var key = key
        while let next = renamedKeys[key], next != key { key = next }
        return key
    }
    /// Each machine's core name as its own `hello` last said it, kept across launches, so removing
    /// a machine that isn't connected right now still knows which core it was (never guessed).
    private var knownCores = (ModelDefaults.building.dictionary(forKey: AppModel.knownCoresKey) as? [String: String]) ?? [:] {
        didSet { defaults.set(knownCores, forKey: Self.knownCoresKey) }
    }
    private static let knownCoresKey = "push.knownCores.v1"
    /// Core names whose record now carries their own send token (this launch), and every core name
    /// a record was written for: once every machine on the phone, and every Mac written to, has its
    /// own token, the original token older builds handed out is revoked. Never sooner.
    private var ownTokenWritten: Set<String> = []
    private var recordKeysWritten: Set<String> = []
    /// Core names whose record was last written carrying the original (`legacy`) relay token, kept
    /// across launches: the original token is revoked only once none is left (each got its own).
    /// First run of a build that tracks this: every core name the phone knows may hold a record an
    /// older build wrote with the original token, so they all start as holders.
    private var legacyHolders = Set(ModelDefaults.building.stringArray(forKey: AppModel.legacyHoldersKey)
                                    ?? Array((ModelDefaults.building.dictionary(forKey: AppModel.knownCoresKey) as? [String: String] ?? [:]).values)) {
        didSet { defaults.set(legacyHolders.sorted(), forKey: Self.legacyHoldersKey) }
    }
    private static let legacyHoldersKey = "push.legacyHolders.v1"
    /// Holders no machine listed, with since when and on how many launches (see `Unpair.orphanCheck`).
    private var holderAbsences: [String: Unpair.Absence] = {
        guard let data = ModelDefaults.building.data(forKey: AppModel.holderAbsencesKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Unpair.Absence].self, from: data)) ?? [:]
    }() {
        didSet { defaults.set(try? JSONEncoder().encode(holderAbsences), forKey: Self.holderAbsencesKey) }
    }
    private static let holderAbsencesKey = "push.holderAbsences.v1"
    /// Holders are checked at most once per launch (each launch counts once).
    private var holdersChecked = false
    /// The holders were seeded from a full pass of this build (every hub answered). Until a later
    /// launch, the shared token is never revoked: the first launch after the upgrade can't know
    /// where older builds wrote it.
    private var holdersSeeded = ModelDefaults.building.bool(forKey: AppModel.holdersSeededKey) {
        didSet { defaults.set(holdersSeeded, forKey: Self.holdersSeededKey) }
    }
    private static let holdersSeededKey = "push.legacyHoldersSeeded.v1"
    private var seededThisLaunch = false
    /// What the last record built for each core carried (see `currentRecord`), read once its write
    /// succeeds.
    private var lastChoice: [String: Unpair.RelayChoice] = [:]
    /// Cores holding a token that no machine on the phone reached, with since when and on how many
    /// launches (see `Unpair.orphanCheck`).
    private var orphanAbsences: [String: Unpair.Absence] = {
        guard let data = ModelDefaults.building.data(forKey: AppModel.orphanAbsencesKey) else { return [:] }
        return (try? JSONDecoder().decode([String: Unpair.Absence].self, from: data)) ?? [:]
    }() {
        didSet { defaults.set(try? JSONEncoder().encode(orphanAbsences), forKey: Self.orphanAbsencesKey) }
    }
    private static let orphanAbsencesKey = "push.orphanAbsences.v1"
    /// What each connected machine's core reached (its `machine.list`), when that answered: to find
    /// tokens no machine on the phone reaches any more.
    private var reachedVia: [String: Set<String>] = [:]
    private var orphansChecked = false

    private func noteCoreName(_ core: String, id: String?, for host: String) {
        // Only for a machine that's on the phone: a late answer for a removed one undoes nothing.
        guard machines.contains(where: { $0.host == host }) else { return }
        coreNames[host] = core
        if knownCores[host] != core { knownCores[host] = core }
        forgetRemoval(of: core, connectingID: id, host: host)
    }

    /// Takes this phone's records out of every removed machine `host`'s core reaches, in `host`'s
    /// queue. Runs on every connect, push token or not (notifications off still leaves records
    /// from before).
    private func scheduleRemovedCleanup(via host: String) {
        guard !isDemo else { return }
        guard !unreachedRemoved.isEmpty || !removedMacs.isEmpty else { return }
        let ids = Self.pushIDs
        enqueuePush(host) { await self.cleanUpRemoved(ids, via: host); return true }
    }

    private func cleanUpRemoved(_ ids: [String], via host: String) async {
        guard let client = calls[host] else { return }
        let listed = (try? await client.call("machine.list", [:]))?["machines"]
        guard case .array(let list)? = listed else { return }
        let entries = Unlink.entries(machineList: .object(["machines": .array(list)]))
        for who in removedMacs {
            let key = who.key
            if await deleteRecord(ids, of: key, entries: entries, client: client, via: host) { removedMachineReached(key) }
        }
    }

    /// A Mac named `core` (core id `connectingID`) is on the phone again: the removed Macs it is
    /// (`Unlink.returning`: the same id, or the same name when an id is missing) aren't removed any
    /// more. Another Mac that only shares the name is left removed.
    private func forgetRemoval(of core: String, connectingID: String? = nil, host: String? = nil) {
        // A removed Mac known by id, met by a core that doesn't say its id from another address:
        // can't be told apart, so it stays removed.
        for who in Unlink.stillUnsure(removedMacs, name: core, id: connectingID, host: host) {
            reportUnlink(Unlink.cantTellLine(who.core))
        }
        // Names that map only to a returning Mac: a revoke still queued under the name is its too.
        for who in Unlink.returning(removedMacs, name: core, id: connectingID, host: host) {
            let key = who.key
            // Its own key, and the other keys its revoke was queued under at removal that no
            // other removed Mac's revoke also uses.
            for k in Unlink.cancelKeys(who, removed: removedMacs) { Task { await relay?.cancelRevoke(for: k) } }
            if let pending = pendingUnlinks[key] {
                reportUnlink("Unlinking \(who.core) from \(Unlink.list(pending.targets.map(\.label))) was called off: \(who.core) is back on this phone.")
            }
            removedMacs.removeAll { $0.key == key }
            if unreachedRemoved.contains(key) { unreachedRemoved.removeAll { $0 == key } }
            // Added back: a pending unlink is called off (the person wants it again).
            pendingUnlinks[key] = nil
            recordBlockers[key] = nil
            if !who.knowsID || MacKey.realID(connectingID) == nil {
                Diagnostics.note("push: \(core) connected and \(who.core) was removed with no core id to compare; " +
                                 "taking it as the same Mac, so it's no longer removed")
            }
            // Its token's revoke (cancelled above), if it already went through: the next
            // registration asks the relay for a new one.
        }
    }

    /// The keys its removal's revoke was really queued under (`revokeTokens`'s answer), other
    /// than its own: what adding it back cancels.
    /// Only for that removal (`removal`): a late answer about an earlier one changes nothing.
    private func recordQueuedAliases(_ queued: [String], for key: String, removal: String) {
        let key = currentKey(key)
        guard let i = removedMacs.firstIndex(where: { $0.key == key }), removedMacs[i].removal == removal else { return }
        // A key it was moved from since (an id learned: `attachID`) had the revoke queued too.
        let movedFrom = renamedKeys.filter { currentKey($0.value) == key }.map(\.key)
        let aliases = Array(Set(queued.filter { $0 != key } + movedFrom)).sorted()
        removedMacs[i].aliases = aliases.isEmpty ? nil : aliases
        // When the answer came: only relay reports read after this can settle them.
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var at = removedMacs[i].queuedAt ?? [:]
        for a in queued where a != key { at[a] = now }
        removedMacs[i].queuedAt = at.isEmpty ? nil : at
    }

    /// This phone's record on removed Mac `key` is deleted (or there was none).
    private func removedMachineReached(_ key: String) {
        let key = currentKey(key)
        if unreachedRemoved.contains(key) { unreachedRemoved.removeAll { $0 == key } }
        unlinkRecordDeleted(key)
    }

    /// One registration or removal at a time per machine, in order: a removal queued after a
    /// registration runs once it's finished, so the registration can't put the record back.
    private var pushWork: [String: Task<Bool, Never>] = [:]

    @discardableResult
    private func enqueuePush(_ host: String, _ op: @escaping @MainActor () async -> Bool) -> Task<Bool, Never> {
        let previous = pushWork[host]
        let task = Task { @MainActor in
            _ = await previous?.value
            if Task.isCancelled { return false }
            return await op()
        }
        pushWork[host] = task
        return task
    }

    private func schedulePushRegistration(on host: String) {
        guard !isDemo else { return }
        enqueuePush(host) { await self.registerForPush(on: host); return true }
    }

    /// This phone's keys in the devices documents: the current one and the old builds'.
    private static var pushIDs: [String] { [phoneID] + legacyPhoneIDs }
    private var pushToken: String?
    /// A terminal a notification asked to open; the list presents it.
    var openRequest: Row?
    /// Starts under way or possibly started, by `StartTarget.id`: kept here, not in the New
    /// session form, so closing and reopening it can't start twice.
    private(set) var starts = StartGate()
    /// A start that failed after its form was closed, for the list to say.
    var startNotice: String?
    /// Waiting prompts already seen (`Row.seenKey`), so the slide-in banner announces each new
    /// one once (`PromptsSeen`), with when each was first seen. Kept across launches, trimmed to
    /// the prompts still waiting (or a week old, when nothing live can say).
    private(set) var promptsSeen = PromptsSeen(times: ((ModelDefaults.building.dictionary(forKey: AppModel.promptsSeenKey)
        as? [String: NSNumber]) ?? [:]).mapValues(\.uint64Value)) {
        didSet { defaults.set(promptsSeen.times.mapValues { NSNumber(value: $0) }, forKey: Self.promptsSeenKey) }
    }
    private static let promptsSeenKey = "banner.promptsSeen.v2"
    /// The prompt on the slide-in banner (`Row.seenKey`), kept here rather than in the banner
    /// view: switching terminal and chat, or to another agent, makes a new banner, and the card
    /// (already seen) must stay until put aside, answered or gone.
    var bannerShowing: String?
    /// Machines whose list has loaded this visit: the banner offers only their prompts, and
    /// whatever waits in a machine's first list of the visit counts as seen, whenever it
    /// arrives. Emptied when the app goes to the background.
    private(set) var listedThisVisit: Set<String> = []
    /// Machines that failed to connect since the app was last in the background (`failures` keeps
    /// older ones): with `listedThisVisit`, which machines have answered one way or the other.
    private(set) var failedThisVisit: Set<String> = []
    /// The menu each waiting prompt shows on its screen (by `Row.promptKey`), once read.
    private(set) var menus: [String: Choices] = [:]
    /// Prompts whose screen was read, menu or not: each is read once.
    private var menusRead: Set<String> = []
    /// Prompts being read now (the list and the banner can ask at once).
    private var menusReading: Set<String> = []

    /// Asks once for permission to notify, then for a push token.
    func setUpPush() async {
        // The demo never asks for notifications or a push token.
        guard !isDemo else { return }
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        Diagnostics.note("push: permission \(granted ? "granted" : "not granted")")
        if granted { UIApplication.shared.registerForRemoteNotifications() }
    }

    func pushTokenArrived(_ token: String) {
        pushToken = token
        for host in calls.keys { schedulePushRegistration(on: host) }
        let name = UIDevice.current.name
        Task { await relay?.apnsTokenArrived(token, name: name) }
    }

    /// The push relay registration (see `RelayRegistration`); its status shows in the machines menu.
    /// A missed-push repair asks iOS for the push token again, which comes back to `pushTokenArrived`.
    @ObservationIgnored private lazy var realRelay = RelayRegistration(environment: PushEnvironment.current,
                                                                       requestAPNsToken: { UIApplication.shared.registerForRemoteNotifications() })
    /// Nil in the demo: it never registers with, or revokes at, the real relay.
    @ObservationIgnored private var relay: RelayRegistration? { isDemo ? nil : realRelay }

    /// On connecting: agents on this Mac that have waited on the person since the phone went away
    /// (`PushRepair`). Rows on machines this one reaches go by their own Mac, whose alert status
    /// this phone may not know, so they count as expected.
    private func checkMissedAlerts(_ host: String, _ board: AttentionBoard) {
        let status = tokenKey(host).flatMap { pushStatus[$0] }
        let waiting = board.items.compactMap { item -> PushRepair.Waiting? in
            guard item.attention == .needsYou, let since = item.terminal.statusMs else { return nil }
            return .init(sinceMs: since, alertsExpected: PushRepair.alertExpected(item, status: item.terminal.machine == nil ? status : nil))
        }
        guard !waiting.isEmpty else { return }
        let away = awayFromMs, back = backAtMs
        Task { await relay?.checkMissedAlerts(waiting: waiting, awayFromMs: away, backAtMs: back) }
    }
    /// Each Mac's own relay send token, by `MacKey` (see `RelayRegistration`).
    private var relayTokens: [String: DeviceRecord.Relay] = [:]
    /// The original token, for Macs without their own yet, until it's revoked.
    private var relayLegacy: DeviceRecord.Relay?
    /// Removed Macs whose token the relay hasn't confirmed revoked yet, for the machines menu.
    private(set) var relayRevoking: [String] = []
    /// Removed Macs whose own token the relay confirmed revoked, and those it couldn't be.
    private(set) var relayRevoked: [String] = []
    private(set) var relayRevokeFailed: [String] = []
    private(set) var sharedRevokeFailed = false
    /// The shared (original) relay token is still live (not yet retired).
    var sharedTokenLive: Bool { relayLegacy != nil }
    /// The same lists, as names for text.
    var relayRevokingNames: [String] { relayRevoking.map(displayName) }
    var relayRevokeFailedNames: [String] { relayRevokeFailed.map(displayName) }

    /// The machines menu's line for each removed Mac the phone couldn't reach, never more
    /// reassuring than the relay's last answer. Its token may still be kept under its name at the
    /// relay (an id learned since, not migrated yet): then that's where its state is.
    var unreachedRemovedLines: [String] {
        unreachedRemoved.map { key in
            let who = removedIdentity(key)
            let lists = Set(relayRevoked).union(relayRevoking).union(relayRevokeFailed)
            // The name only when its revoke was queued for this Mac (never another Mac's revoke).
            let alias = who.statusKeys.first { $0 != key && lists.contains($0) }
            let relayKey = !lists.contains(key) ? alias ?? key : key
            let reachedNow = Set(machines.compactMap { tokenKey($0.host) }).union(reachedVia.values.joined())
            return Unpair.removedLine(who.core, Unpair.revokeState(of: relayKey, confirmed: Set(relayRevoked), pending: Set(relayRevoking),
                                                                   failed: Set(relayRevokeFailed)),
                                      sharedTokenLive: sharedTokenLive, sharedName: who.sharedToken,
                                      stillUsed: who.sharedToken.map(reachedNow.contains) ?? false)
        }
    }
    private(set) var relayStatus: RelayRegistration.Status = .waiting
    /// When each Mac's own token expires unless this phone reaches it first, by `MacKey`.
    private var relayExpiry: [String: UInt64] = [:]

    /// The machines menu's lines for Macs whose alerts stop within a week, or have stopped,
    /// because this phone hasn't reached them (`PairingExpiry`). Removed Macs have their own lines.
    var alertExpiryLines: [String] {
        PairingExpiry.lines(expiry: MacKey.rekey(relayExpiry, keyMapping), excluding: removedKeys,
                            nowMs: UInt64(Date().timeIntervalSince1970 * 1000), name: displayName)
    }
    /// What each Mac said about its alerts to this phone when last registered on (`PushStatus`), by `MacKey`.
    private var pushStatus: [String: PushStatus.Entry] = [:]

    private func notePushStatus(_ key: String, _ entry: PushStatus.Entry?) {
        if pushStatus[key] != entry { pushStatus[key] = entry }
        // Written under its id: a copy still under the Mac's old name goes.
        for (name, to) in keyMapping where to == key && name != key && pushStatus[name] != nil { pushStatus[name] = nil }
    }

    /// Reads what a Mac says about this phone's alerts and keeps it under `key`. A read that fails
    /// keeps what was known (returned as is); only "no document" or "no entry" clears it.
    private func readPushStatus(_ key: String?, ids: [String], client: some CoreCalling, on machine: String?, name: String) async -> PushStatus.Entry? {
        do {
            let entry = try await PushStatus.fetch(ids: ids, with: client, on: machine)
            if let key { notePushStatus(key, entry) }
            return entry
        } catch {
            Diagnostics.note("push: couldn't read \(name)'s alert status for this phone: \(error)")
            return key.flatMap { pushStatus[$0] }
        }
    }

    /// Macs whose status says they removed this phone (they don't hold back the shared token's retirement).
    private var removedHere: Set<String> {
        Set(MacKey.rekey(pushStatus, keyMapping).filter(\.value.removed).keys)
    }

    /// The status keys each connected machine registers through (its hub entries), for pruning.
    private var statusVia: [String: Set<String>] = [:]

    /// Drops status for Macs this phone no longer registers with, directly or through a hub.
    private func prunePushStatus() {
        let keep = Set(machines.compactMap { tokenKey($0.host) }).union(statusVia.filter { calls[$0.key] != nil }.values.joined())
        let kept = pushStatus.filter { keep.contains($0.key) || keep.contains(keyMapping[$0.key] ?? "") }
        if kept.count != pushStatus.count { pushStatus = kept }
    }

    /// While a Mac reached through `host` has removed this phone, registration there runs again every
    /// few minutes, so "Allow again" on that Mac takes effect without a reconnect.
    private var removedRecheck: [String: Task<Void, Never>] = [:]
    private static let removedRecheckEvery: Duration = .seconds(180)

    private func recheckRemoved(on host: String, removedThere: Bool) {
        guard removedThere else {
            removedRecheck.removeValue(forKey: host)?.cancel()
            return
        }
        guard removedRecheck[host] == nil else { return }
        removedRecheck[host] = Task { [weak self] in
            try? await Task.sleep(for: Self.removedRecheckEvery)
            guard let self, !Task.isCancelled else { return }
            self.removedRecheck[host] = nil
            // Gone or disconnected: its next connect registers anyway.
            if self.calls[host] != nil { self.schedulePushRegistration(on: host) }
        }
    }

    /// The machines menu's lines for Macs whose alerts to this phone have a problem: switched off or
    /// removed there, or the last alert failed. Quiet when all is well. Removed Macs have their own lines.
    var alertStatusLines: [String] {
        PushStatus.lines(MacKey.rekey(pushStatus, keyMapping).filter { !removedKeys.contains($0.key) }, name: displayName)
    }
    /// The original token is being revoked (asked once per launch).
    private var legacyRevokeAsked = false

    private func relayChanged(_ report: RelayRegistration.Report) {
        relayStatus = report.status
        if relayRevoking != report.revoking { relayRevoking = report.revoking }
        if relayRevoked != report.revoked { relayRevoked = report.revoked }
        if relayRevokeFailed != report.revokeFailed { relayRevokeFailed = report.revokeFailed }
        if sharedRevokeFailed != report.sharedRevokeFailed { sharedRevokeFailed = report.sharedRevokeFailed }
        // An alias whose revoke the relay settled (confirmed, or refused for good) is no longer
        // cancelled on add-back.
        let settled = Set(report.revoked + report.revokeFailed).subtracting(report.revoking)
        let settledMacs = removedMacs.map { $0.settling(settled, reportAtMs: report.atMs) }
        if settledMacs != removedMacs { removedMacs = settledMacs }
        if relayExpiry != report.expiry { relayExpiry = report.expiry }
        guard report.tokens != relayTokens || report.legacy != relayLegacy else { return }
        relayTokens = report.tokens
        relayLegacy = report.legacy
        for host in calls.keys { schedulePushRegistration(on: host) }
    }

    /// Once per launch, when every machine on the phone is connected and has said what it reaches
    /// (on this connection): note the Macs holding a token that none of them lists, and revoke a
    /// token only once its Mac has gone unlisted on several launches over a week (an indirect Mac
    /// that left its hub). herdr-core's `machine.list` lists every machine a core has added and
    /// every network member, offline ones included (as `unreachable`), so a Mac that's merely
    /// asleep is still listed; the wait covers a hub that's renamed or briefly misconfigured.
    private func revokeOrphanedTokens() {
        guard !orphansChecked else { return }
        let hosts = Set(machines.map(\.host))
        guard !hosts.isEmpty, hosts.allSatisfy({ calls[$0] != nil && reachedVia[$0] != nil }) else { return }
        let direct = machines.compactMap { tokenKey($0.host) }
        guard direct.count == machines.count else { return } // a core name not known yet
        orphansChecked = true
        let reached = Set(direct).union(hosts.compactMap { reachedVia[$0] }.joined()).union(namedFallbacks)
        let (absences, orphans) = Unpair.orphanCheck(previous: orphanAbsences, held: Set(ownTokens.keys), reached: reached,
                                                     alreadyRevoking: Set(relayRevoking),
                                                     nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
        orphanAbsences = absences
        if !absences.isEmpty {
            Diagnostics.note("push relay: not reached this launch: " +
                             absences.keys.sorted().map { "\($0) (\(absences[$0]!.launches) launch(es))" }.joined(separator: ", "))
        }
        guard !orphans.isEmpty else { return }
        Diagnostics.note("push relay: no machine on this phone has reached \(orphans.sorted().joined(separator: ", ")) on \(Unpair.orphanLaunches) " +
                         "launches over a week; revoking their send tokens")
        Task { await relay?.revokeTokens(for: orphans.sorted()) }
    }

    /// Every machine the machines on this phone list (removed ones aside), or nil while one of them
    /// isn't connected or hasn't answered `machine.list` on its current connection.
    private func listedEverywhere() -> Set<String>? {
        let hosts = machines.map(\.host)
        guard hosts.allSatisfy({ calls[$0] != nil && reachedVia[$0] != nil }) else { return nil }
        return Set(hosts.compactMap { reachedVia[$0] }.joined()).subtracting(removedKeys)
    }

    /// The key a machine's own send token is kept under (`MacKey`): its core id where known, else
    /// its core name.
    private func tokenKey(_ host: String) -> String? {
        (coreNames[host] ?? knownCores[host]).map { MacKey.of(name: $0, id: knownCoreIDs[host]) }
    }

    /// Name keys from before ids that can move onto id keys now (`MacKey.migration`), from every
    /// Mac the phone knows of: on the phone, on its hubs' lists, and removed.
    /// Only once every machine on the phone has a known list (this launch's, or the last one
    /// saved): until then a Mac only a hub lists may share a name, so nothing moves.
    private func keyMigration() -> [String: String] {
        var sources: [(name: String, id: String?)] = machines.compactMap { m in
            (coreNames[m.host] ?? knownCores[m.host]).map { ($0, knownCoreIDs[m.host]) }
        }
        let lists = hubLists()
        for entries in lists.values { sources += entries.map { ($0.name, $0.id) } }
        sources += removedMacs.map { ($0.core, $0.id) }
        return MacKey.migration(sources, listsKnown: machines.allSatisfy { lists[$0.host] != nil })
    }

    /// One hub's entry as saved across launches: enough to tell which names and ids it lists.
    private struct SavedEntry: Codable {
        var name: String
        var host: String
        var id: String
    }

    /// Each machine's last `machine.list` (names, hosts, ids), kept across launches so the key
    /// migration at launch knows every Mac a hub lists before the hubs answer again.
    private var savedLists: [String: [SavedEntry]] = {
        guard let data = ModelDefaults.building.data(forKey: AppModel.savedListsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: [SavedEntry]].self, from: data)) ?? [:]
    }() {
        didSet { defaults.set(try? JSONEncoder().encode(savedLists), forKey: Self.savedListsKey) }
    }
    private static let savedListsKey = "push.hubLists.v1"

    /// A machine's `machine.list` answered: kept for this launch (`listedBy`) and saved.
    private func noteList(_ host: String, _ entries: [Unlink.Entry]) {
        listedBy[host] = entries
        let saved = entries.map { SavedEntry(name: $0.name, host: $0.host, id: $0.id) }
        if savedLists[host].map({ $0.map(\.name) != saved.map(\.name) || $0.map(\.id) != saved.map(\.id) || $0.map(\.host) != saved.map(\.host) }) ?? true {
            savedLists[host] = saved
        }
    }

    /// Each machine's list: this launch's where it answered, else the last one saved.
    private func hubLists() -> [String: [Unlink.Entry]] {
        var out = savedLists.mapValues { $0.map { Unlink.Entry(name: $0.name, host: $0.host, id: $0.id) } }
        for (host, entries) in listedBy { out[host] = entries }
        return out.filter { host, _ in machines.contains { $0.host == host } }
    }

    /// The name-to-id moves applied to what's kept here (the relay's tokens move in the actor).
    private var keyMapping: [String: String] = [:]
    /// Names whose token a record was written with this launch because its Mac's token hadn't
    /// moved onto its id yet (`RelayChoice.named`): still in use, so the orphan check keeps them.
    private var namedFallbacks: Set<String> = []

    private func adoptKeys(_ mapping: [String: String]) {
        keyMapping = mapping
        guard !mapping.isEmpty else { return }
        let holders = MacKey.rekey(legacyHolders, mapping)
        if holders != legacyHolders { legacyHolders = holders }
        let absences = MacKey.rekey(holderAbsences, mapping)
        if absences != holderAbsences { holderAbsences = absences }
        let orphans = MacKey.rekey(orphanAbsences, mapping)
        if orphans != orphanAbsences { orphanAbsences = orphans }
        ownTokenWritten = MacKey.rekey(ownTokenWritten, mapping)
        let status = MacKey.rekey(pushStatus, mapping)
        if status != pushStatus { pushStatus = status }
        recordKeysWritten = MacKey.rekey(recordKeysWritten, mapping)
        lastChoice = MacKey.rekey(lastChoice, mapping)
    }

    /// Each Mac's own token by key, counting one the relay still keeps under its old name.
    private var ownTokens: [String: DeviceRecord.Relay] { MacKey.rekey(relayTokens, keyMapping) }

    /// The Live Activity's tokens (hex), sent along in this phone's device record.
    private var activityToken: String?
    private var activityStartToken: String?

    func activityTokensChanged(update: String?, start: String?) {
        guard update != activityToken || start != activityStartToken else { return }
        activityToken = update
        activityStartToken = start
        for host in calls.keys { schedulePushRegistration(on: host) }
        Task { await relay?.activityTokenChanged(update) }
    }

    /// A connected machine's core name (its `hello`), once known.
    func coreName(for host: String) -> String? { coreNames[host] }

    /// Tells a machine's core where to push: this phone's token and its notify key, in the
    /// `herdr-mobile-devices` document. The Mac running each agent reads it from its own core,
    /// so it's also written to every machine that core reaches.
    private func registerForPush(on host: String) async {
        // No vendor ID yet (e.g. a background launch before the first unlock): wait, rather than
        // registering under a placeholder key that another phone could share.
        guard pushToken != nil, let client = calls[host], UIDevice.current.identifierForVendor != nil, !Task.isCancelled else { return }
        // Before the first write, so the first record after an upgrade carries the Mac's own token
        // (kept under its name until now).
        adoptKeys(keyMigration())
        do {
            let notifyKey = try NotifyKey.ensure(accessGroup: SharedKeychain.group).base64EncodedString()
            let id = Self.phoneID
            let old = Self.legacyPhoneIDs
            // Built afresh right before each write (after the document is read), so a retry carries
            // the current relay token, and a machine removed meanwhile gets nothing.
            let record = { @Sendable (target: String?, entry: Unlink.Entry?, hub: [Unlink.Entry]) in
                { @Sendable @MainActor () throws -> DeviceRecord in
                    try self.currentRecord(notifyKey: notifyKey, host: host, client: client, target: target, entry: entry, hub: hub)
                }
            }
            // What this Mac says about its alerts to this phone (`PushStatus`): shown in the machines
            // menu when something's wrong, and a Mac that removed this phone gets no record from it.
            let ids = [id] + old
            // Macs that removed this phone: no record, no renewal and no token minted for them, and
            // they don't hold back retiring the shared token (they get nothing from this phone).
            var removedThere: Set<String> = []
            let hostKey = tokenKey(host)
            if PushStatus.blocksRegistration(await readPushStatus(hostKey, ids: ids, client: client, on: nil, name: host)) {
                Diagnostics.note("push: \(host) removed this phone from its alerts; not registering there")
                if let hostKey { removedThere.insert(hostKey) }
            } else {
                try await PushRegistration.register(deviceID: id, replacing: old, with: client, record: record(nil, nil, []))
                if let hostKey { noteWritten(hostKey) }
            }
            // The Macs this phone reached on this connection (this one, and each written through it
            // below): their alert pairing is renewed (`PairingExpiry`).
            var reached = Set([hostKey].compactMap { $0 }).subtracting(removedThere)
            let machines = try? await client.call("machine.list", [:])
            let entries = Unlink.entries(machineList: machines)
            if case .array = machines?["machines"] {
                // By key: the entry's core id where the hub says it, else the hub's name for it.
                // Only entries registration writes to: a removed Mac's own entry never keeps a
                // token under its name alive.
                reachedVia[host] = Unpair.reachedKeys(entries, removed: removedMacs)
                noteList(host, entries)
            }
            // Tokens kept under a name before its Mac's id was known move onto the id key.
            adoptKeys(keyMigration())
            // A machine removed from this phone may still be reachable from this one: never write to
            // it (`scheduleRemovedCleanup` takes the record out there on every connect).
            // A machine the phone is connected to itself gets its own record (with the relay token)
            // from its own registration: don't overwrite it with the indirect one.
            // By id where both are known: another Mac sharing a connected Mac's name still gets one.
            let direct = calls.keys.compactMap { h in coreNames[h].map { (name: $0, id: knownCoreIDs[h]) } }
            // Removed Macs are skipped by `Unlink.registrationSkip`: confirmed matches (by core id
            // where both are known), network entries under their name, the hub's name equal to a
            // removed Mac's with no id to compare (as before ids), and wherever record cleanup
            // deletes (else the two would fight); that last kind is shown in the machines menu.
            // Unconfirmed look-alikes are still registered on.
            let removedNow = removedMacs
            let maybe = Unlink.maybeSkipped(entries, removed: removedNow)
            registrationSkipped[host] = maybe.isEmpty ? nil : maybe.map {
                "Not sending alerts through \(coreLabel(host))'s entry \($0.name): it may be \($0.core), which you removed."
            }
            let others = Unlink.registerable(entries, removed: removedNow).compactMap { name in
                entries.first { $0.name == name }
            }.filter { !Unlink.isDirect($0, direct) }
            for entry in others {
                let machine = entry.name
                do {
                    if PushStatus.blocksRegistration(await readPushStatus(Unlink.key(entry), ids: ids, client: client, on: machine, name: machine)) {
                        Diagnostics.note("push: \(machine) removed this phone from its alerts; not registering there")
                        removedThere.insert(Unlink.key(entry))
                        continue
                    }
                    try await PushRegistration.register(deviceID: id, replacing: old, with: client, on: machine,
                                                        record: record(machine, entry, entries))
                    noteWritten(Unlink.key(entry))
                    reached.insert(Unlink.key(entry))
                }
                catch is CancellationError { Diagnostics.note("push: not registering on \(machine): removed meanwhile") }
                catch { Diagnostics.note("push: couldn't register on \(machine): \(error)") }
            }
            Diagnostics.note("push: registered on \(host) and \(others.count) machine(s) it reaches")
            // Each Mac gets a send token of its own; ask the relay for the ones still missing (the
            // records are written again once they arrive).
            let own = ownTokens
            let gone = removedKeys
            let missing = Set(([tokenKey(host)].compactMap { $0 } + others.map(Unlink.key))
                .filter { own[$0] == nil && !gone.contains($0) && !removedThere.contains($0) })
            // Status kept only for Macs this phone still registers with: directly, or through a hub.
            statusVia[host] = Set(others.map(Unlink.key))
            prunePushStatus()
            recheckRemoved(on: host, removedThere: !removedThere.isEmpty)
            let mapping = keyMapping
            if !missing.isEmpty || !mapping.isEmpty { Task { await relay?.wantTokens(for: missing, adopting: mapping) } }
            let renew = reached.subtracting(gone)
            if !renew.isEmpty { Task { await relay?.reached(renew) } }
            let cores = (self.machines.map { tokenKey($0.host) } + recordKeysWritten.map { Optional($0) })
                .filter { $0.map { !gone.contains($0) } ?? true }
            let listed = listedEverywhere()
            if let listed, !holdersSeeded {
                let direct = Set(self.machines.compactMap { tokenKey($0.host) })
                legacyHolders = Unpair.seedHolders(legacyHolders, listed: listed, cores: direct, ownWritten: ownTokenWritten)
                holdersSeeded = true
                seededThisLaunch = true
                Diagnostics.note("push relay: recorded \(legacyHolders.count) Mac(s) that may hold the shared token; it isn't retired before the next launch")
            }
            if let listed, !holdersChecked {
                // A holder that's no machine's core any more (renamed, or gone from every hub) can't
                // be written its own token, so it would hold the shared token back forever. It's let
                // go only after it went unlisted on several launches over a week (as for orphaned
                // tokens), so a hub briefly missing a Mac can't cost that Mac the shared token. A
                // renamed Mac is still listed under its new name, so it still has to get its own.
                holdersChecked = true
                let real = listed.union(self.machines.compactMap { tokenKey($0.host) })
                let (absences, stale) = Unpair.orphanCheck(previous: holderAbsences, held: legacyHolders, reached: real,
                                                           alreadyRevoking: [], nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
                holderAbsences = absences
                if !stale.isEmpty {
                    Diagnostics.note("push relay: no machine has listed \(stale.sorted().joined(separator: ", ")) on \(Unpair.orphanLaunches) " +
                                     "launches over a week; not waiting on them to retire the shared token")
                    legacyHolders.subtract(stale)
                }
            }
            if !legacyRevokeAsked, relayLegacy != nil,
               Unpair.legacyCanGo(cores: cores, given: ownTokenWritten.union(removedHere), listed: listed,
                                  holders: legacyHolders.subtracting(removedKeys).subtracting(removedHere),
                                  seeded: holdersSeeded && !seededThisLaunch) {
                legacyRevokeAsked = true
                Task { await relay?.revokeLegacy() }
            }
            revokeOrphanedTokens()
        } catch {
            Diagnostics.note("push: registration on \(host) failed: \(error)")
        }
    }

    /// This phone's device record as it stands now, for a write to `host`'s core (`target`: a
    /// machine that core reaches). It carries that Mac's own relay send token, never another's, so
    /// a Mac (or anyone who can read its documents) holds only its own; until it has one, the
    /// original token it always had (while that isn't revoked), so it's never left without. Throws `CancellationError` when the write must not happen: `host`
    /// was removed or reconnected (another connection), or `target` is a removed machine.
    private func currentRecord(notifyKey: String, host: String, client: FramedClient, target: String?,
                               entry: Unlink.Entry? = nil, hub: [Unlink.Entry] = []) throws -> DeviceRecord {
        guard let token = pushToken, calls[host] === client else { throw CancellationError() }
        // A write through a hub always comes with its entry.
        if target != nil, entry == nil { throw CancellationError() }
        // Checked again right before the write: a Mac removed since the list was read (by its core
        // id, or under any name the hub gives it when there's no id to compare) gets nothing.
        if let entry, Unlink.registrationSkip(entry, in: hub, removed: removedMacs) != nil { throw CancellationError() }
        let key = entry.map(Unlink.key) ?? tokenKey(host)
        // Until its token moves onto its id (the migration waits for every hub's list), the one
        // its record already carried under its name.
        let name = entry?.name ?? coreNames[host] ?? knownCores[host]
        let choice = Unpair.relayChoice(for: key, name: name.flatMap { removedKeys.contains($0) ? nil : $0 }, own: ownTokens,
                                        legacy: relayLegacy)
        if let key { lastChoice[key] = choice }
        return DeviceRecord(token: token, environment: PushEnvironment.current, notifyKey: notifyKey,
                            topic: "com.kfiducia.kelpie", name: UIDevice.current.name,
                            updatedMs: UInt64(Date().timeIntervalSince1970 * 1000),
                            activityToken: activityToken, activityStartToken: activityStartToken,
                            relay: choice.relay)
    }

    /// A record for Mac `core` (its key) was written: remember which relay token it carries.
    private func noteWritten(_ core: String) {
        recordKeysWritten.insert(core)
        switch lastChoice[core] {
        case .own?:
            ownTokenWritten.insert(core)
            legacyHolders.remove(core)
        case .named(let name, _)?:
            // Its name's token, not yet its own by id: doesn't count toward retiring the shared
            // token, and keeps that name reached.
            ownTokenWritten.remove(core)
            namedFallbacks.insert(name)
        case .legacy?:
            ownTokenWritten.remove(core)
            legacyHolders.insert(core)
        case .none?, nil:
            ownTokenWritten.remove(core)
        }
    }

    /// A notification button or tap: find the agent, then do what was asked.
    func handle(_ action: PushAction, for message: PushMessage) async {
        // A note answers nothing; one that names no terminal just opens the app.
        if message.isNote && (action != .open || message.terminal.isEmpty) { return }
        // Connecting, sending and then confirming can outlast the app being in front.
        let time = BackgroundTime()
        defer { time.end() }
        await connectAll()
        // Only the machine this push is about: a sleeping laptop elsewhere doesn't delay an Approve.
        _ = await waitUntil { locate(message) != nil }
        guard let (host, address) = locate(message) else {
            lastError = "Couldn't find \(message.title) on your machines."
            if action != .open { notifyLocally("Couldn't find \(message.title) on your machines. Nothing was typed.") }
            return
        }
        switch action {
        case .open:
            if let row = rows.first(where: { $0.machine == host && $0.item.terminal.address == address }) { openRequest = row }
        case .approve, .deny, .reply:
            guard let client = calls[host] else { return }
            var asked = Asked(terminal: address, turn: message.turn, statusMs: message.statusMs, record: message.record,
                              kind: message.kind, msg: message.msg)
            let answer: Answer = switch action {
            case .approve: .approve
            case .deny: .deny
            case .reply(let text): .reply(text)
            case .open: .approve
            }
            // The banner and the list show the same dialog: what happens here shows there too.
            // Found before sending: the row's status moves on once the answer takes.
            let row = rows.first { $0.machine == host && $0.item.terminal.address == address
                && $0.item.terminal.turn == message.turn && $0.item.terminal.statusMs == message.statusMs
                && $0.item.blocked?.status.msg == message.msg }
            // Already on its way from the list or the banner: that one reports.
            if let row, answerStates[row.promptKey] == .checking { return }
            // What the app has read of that dialog binds the button too: the screen must still ask it.
            if let row, promptDetail(for: row) != nil { asked.menu = menus[row.promptKey]?.key }
            let mark = { (state: AnswerState?) in
                if let row { self.answerStates[row.promptKey] = state }
            }
            mark(.checking)
            do {
                let done = try await client.answer(answer, to: asked) { Diagnostics.refused($0) }
                Diagnostics.note("push: answered \(address) on \(host)")
                if let next = done.next {
                    // Still waiting, on something else: say what, never just "answered".
                    if let row { settle(row, done, next: next) }
                    notifyLocally("\(message.title) on \(host) is now asking: \(next.summary)")
                } else {
                    mark(done.rowState)
                }
            } catch {
                mark(AnswerState(failure: error))
                if case AnswerError.landedElsewhere(let now) = error {
                    Diagnostics.note("push: answer to \(address) on \(host) landed elsewhere (\(now.status ?? "no status"), turn \(now.turn) vs \(asked.turn))")
                }
                // A lock-screen button never fails silently: the app may not stay in front.
                let text = answerFailure(error, on: host)
                lastError = text
                notifyLocally(text)
            }
        }
    }

    /// What an answer that didn't go (or went astray) says, naming the machine.
    private func answerFailure(_ error: Error, on host: String) -> String {
        switch error {
        case AnswerError.stale: "That prompt changed before your answer went through. Nothing was typed."
        case AnswerError.unreadable: "Can't read the prompt on \(host): open the terminal. Nothing was typed."
        case AnswerError.unnumbered: "That prompt on \(host) is a plain list the phone can't answer: open the terminal. Nothing was typed."
        case AnswerError.landedElsewhere: "The dialog changed while your answer was being sent. Check \(host)'s terminal."
        case AnswerError.ambiguous: "More than one prompt may be waiting on \(host): open the terminal. Nothing was typed."
        case AnswerError.didNotTake: "Didn't take: still waiting, open the terminal on \(host)."
        case AnswerError.unconfirmed: "Couldn't confirm your answer went through: check \(host)'s terminal."
        case AnswerError.clipped: "The prompt on \(host) is taller than the terminal: open it to answer."
        default: describe(error)
        }
    }

    /// A local notification with the text alone: what happened to a lock-screen answer.
    private func notifyLocally(_ text: String) { LocalNotice.post(text) }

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
    /// What became of an answer to a dialog (`Row.promptKey`), shown in place of its buttons.
    private(set) var answerStates: [String: AnswerState] = [:] {
        didSet {
            for (key, state) in answerStates where state == .answered { answered.insert(key) }
        }
    }
    /// Dialogs whose answer this phone sent and the core took (the claim's own key). Only these
    /// make a later "already answered" a success: a claim can also stand for a send that failed
    /// part way, where the key may never have arrived, and that should still say so.
    private var delivered: Set<Asked> = []

    func answer(_ answer: Answer, to row: Row) async {
        guard var asked = Asked(row.item), let client = calls[row.machine] else {
            lastError = "Not connected to \(row.machine)."
            return
        }
        // Bound to what the row showed of the screen, when it showed any.
        if case .choose(_, let key) = answer { asked.menu = key }
        else if promptDetail(for: row) != nil { asked.menu = menus[row.promptKey]?.key }
        guard answerStates[row.promptKey] != .checking else { return }
        answerStates[row.promptKey] = .checking
        do {
            let done = try await client.answer(answer, to: asked) { Diagnostics.refused($0) }
            delivered.insert(asked)
            if let next = done.next { settle(row, done, next: next) } else { answerStates[row.promptKey] = done.rowState }
        } catch AnswerError.alreadyAnswered where asked.menu != nil && delivered.contains(asked) {
            // A second tap (or the notification's button, then the banner's) on a dialog this
            // phone already answered: the first went through; nothing more is typed.
            answerStates[row.promptKey] = .answered
        } catch {
            answerStates[row.promptKey] = AnswerState(failure: error)
            lastError = answerFailure(error, on: row.machine)
            // What the row shows of the screen is out of date: read it again.
            if case AnswerError.stale = error {
                forgetMenu(row.promptKey)
                await loadMenu(for: row)
            }
        }
    }

    /// An answer went through and the agent is still waiting. Under a new status the row has a
    /// new key and needs nothing; under the same one, the old key takes the new dialog's menu,
    /// so its buttons come back for that one.
    private func settle(_ row: Row, _ done: Answered, next: NextPrompt) {
        let key = row.promptKey
        answerStates[key] = done.rowState
        if next.sameStatus { menus[key] = next.menu }
    }

    private func forgetMenu(_ key: String) {
        menus[key] = nil
        menusRead.remove(key)
    }

    /// A permission prompt as the screen words it, the command included: the status only
    /// summarizes, and two prompts can share a summary.
    func promptDetail(for row: Row) -> String? {
        guard row.item.blocked?.status.kind == "permission", let menu = menus[row.promptKey],
              menu.permission || menu.guarded else { return nil }
        return menu.detail
    }

    /// These waiting rows have been seen (opened, listed in front of the person, or on the
    /// banner): the banner won't announce them again, on any screen or after a relaunch.
    func markPromptsSeen(_ rows: [Row]) {
        let keys = rows.filter { $0.item.attention == .needsYou }.map(\.seenKey)
        guard !keys.isEmpty else { return }
        notePromptsSeen(keys)
    }

    /// A machine's first list this visit, whenever it arrives: whatever waits in it counts as
    /// already waiting, not news for the banner (the list shows it, and pushes brought it). A
    /// Mac that wakes mid-visit doesn't banner the prompts it brings; the banner errs quiet.
    private func promptsWaitingAtLoad(_ host: String, _ board: AttentionBoard) {
        let core = coreLabel(host)
        let keys = board.items(now: now).filter { $0.attention == .needsYou }
            .map { PromptsSeen.key(agent: Reach.key(address: $0.terminal.address, onCore: core), item: $0) }
        notePromptsSeen(keys)
    }

    private static var nowMs: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    private func notePromptsSeen(_ keys: [String]) {
        var seen = promptsSeen
        // Pruned first, then marked: what's being marked seen now stays seen, even if a list
        // a moment behind (a lagging relay) doesn't show it waiting yet.
        var changed = pruned(&seen)
        changed = seen.insert(keys, at: Self.nowMs) || changed
        // Only a real change is written (and observed).
        if changed { promptsSeen = seen }
    }

    private func prunePromptsSeen() {
        guard !promptsSeen.times.isEmpty else { return }
        var seen = promptsSeen
        if pruned(&seen) { promptsSeen = seen }
    }

    /// Drops seen prompts that stopped waiting (`PromptsSeen.prune`). Judged on every list's
    /// copy, not the deduped rows: a relayed copy a moment behind the direct one mustn't make a
    /// prompt still waiting look gone. Only current copies count (link live, list loaded this
    /// visit, line to the agent's machine up): an offline machine's frozen list says nothing.
    /// A relayed copy counts only once this connection has read which lines are down
    /// (`awayReadThisConnect`): before that, a frozen one would look current.
    private func pruned(_ seen: inout PromptsSeen) -> Bool {
        var copies: [PromptsSeen.Copy] = []
        var liveCores: Set<String> = []
        // Machines listed directly this visit, link up or not: judged by their own lists only.
        let reachedDirectly = Set(listedThisVisit.map(coreLabel))
        for (host, board) in boards {
            let core = coreLabel(host)
            let live = links[host] == .live && listedThisVisit.contains(host)
            let linesKnown = awayReadThisConnect.contains(host)
            if live { liveCores.insert(core) }
            for item in board.items(now: now) {
                let address = item.terminal.address
                let agent = Reach.key(address: address, onCore: core)
                let relayed = Reach.firstHop(address) != nil
                copies.append(PromptsSeen.Copy(
                    agent: agent,
                    waiting: item.attention == .needsYou ? PromptsSeen.key(agent: agent, item: item) : nil,
                    current: live && (!relayed || linesKnown) && offlineSince(host: host, address: address) == nil,
                    direct: !relayed))
            }
        }
        return seen.prune(copies, liveCores: liveCores, reachedDirectly: reachedDirectly, nowMs: Self.nowMs)
    }

    /// The options a waiting row's question offers, read off its screen the way the desktop
    /// board does: Claude Code's status only carries a one-line summary of them.
    ///
    /// None for a permission prompt (Approve/Deny answer it) and none for a permission or
    /// guard-hook dialog found under another status: its buttons would be a bare Yes/No for a
    /// command the phone doesn't show. Those are answered in the terminal.
    func menu(for row: Row) -> Choices? {
        guard row.item.blocked != nil, row.item.blocked?.status.kind != "permission",
              let menu = menus[row.promptKey], !menu.looksLikePermission, !menu.guarded,
              (1...Choices.maxButtons).contains(menu.options.count) else { return nil }
        return menu
    }

    /// Replies to a standing ask: the text with Enter, once a fresh read shows the agent still
    /// standing by that same ask (`replyToAsk` in HerdrKit). True when it was sent.
    func replyToAsk(_ text: String, to row: Row) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        // The ask the person saw and replied to: a newer one on the row must not take this reply.
        guard let ask = row.item.ask else {
            lastError = CommandError.askGone.localizedDescription
            return false
        }
        guard let client = calls[row.machine] else {
            lastError = "Not connected to \(row.machine)."
            return false
        }
        do {
            try await client.replyToAsk(text, terminal: row.item.terminal.address, askedAt: ask.askedAt)
            answered.insert(row.promptKey)
            return true
        } catch let error as CommandError where error.mayHaveBeenTyped {
            // It may be typed already, or was, somewhere else: no second send from here (the
            // field goes, as when answered), and the person is told to look.
            answered.insert(row.promptKey)
            lastError = error.localizedDescription
        } catch let error as CommandError {
            lastError = error.localizedDescription
        } catch RPCError.server(_, let message, _) {
            // The core refused it, e.g. a dialog came up after the check.
            lastError = "Not sent: \(message)"
        } catch {
            lastError = "Couldn't send the reply to \(row.machine): \(describe(error))"
        }
        return false
    }

    /// Reads a waiting row's screen for its menu, once per prompt. The status can arrive a
    /// moment before the menu is drawn, so an empty screen is read again a couple of times.
    func loadMenu(for row: Row) async {
        let key = row.promptKey
        // A new prompt on this agent: what was kept about its earlier ones is spent.
        answered = answered.filter { !PromptsSeen.replaced($0, by: key) }
        answerStates = answerStates.filter { !PromptsSeen.replaced($0.key, by: key) }
        // An ask has no dialog on screen: nothing to read options off.
        guard row.item.attention == .needsYou, row.item.blocked != nil,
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

    /// Starts a session and returns its row, to open it at once.
    ///
    /// Each start carries its own tag (`Launch.launchLabel`). When the answer doesn't come back
    /// (a timeout, a dropped connection), the Mac may still have started it, so this looks for
    /// the tagged terminal before giving up; if it can't find it, it throws
    /// `StartFailure.mayHaveStarted` rather than inviting a second start. Throws `StartFailure`.
    func start(_ program: Launch.Program, folder: String, space: Launch.Space?, on host: String, machine: String? = nil) async throws -> Row {
        let target = StartTarget(host: host, machine: machine)
        guard starts.begin(target.id) else { throw StartFailure.unexpected(starts.block(target.id)?.message ?? "") }
        do {
            let row = try await run(program, folder: folder, space: space, on: host, machine: machine)
            starts.finish(target.id, failure: nil)
            return row
        } catch {
            let failure = StartFailure.classify(error, machine: target.name)
            starts.finish(target.id, failure: failure)
            if failure.mayHaveStarted {
                Task {
                    try? await Task.sleep(for: .seconds(StartGate.grace))
                    starts.expire()
                }
            }
            throw failure
        }
    }

    private func run(_ program: Launch.Program, folder: String, space: Launch.Space?, on host: String, machine: String?) async throws -> Row {
        let hostName = host.split(separator: ".").first.map(String.init) ?? host
        guard let client = calls[host] else { throw StartFailure.notConnected(machine: hostName) }
        let began = ContinuousClock.now
        defer {
            let took = ContinuousClock.now - began
            if took > .seconds(5) { Diagnostics.note("slow start on \(host): \(took.components.seconds)s") }
        }
        // Asked before the start, so a cancelled probe isn't mistaken for an unanswered start.
        let platform = await startPlatform(of: host, machine: machine, folders: [folder, space?.folder ?? ""])
        let launch = UUID().uuidString
        let terminal: Terminal
        do {
            var params = Launch.runParams(program, folder: folder, space: space, launch: launch, platform: platform)
            // On a machine this core reaches: its terminal comes back as `machine/tN`.
            if let machine { params["on"] = .string(machine) }
            let result = try await client.call("terminal.run", params, timeout: .seconds(30))
            terminal = try result.decode(Terminal.self)
        } catch RPCError.server(_, let message, _) {
            // The core answered and refused: nothing started.
            throw StartFailure.refused(message)
        } catch {
            Diagnostics.note("start on \(host) unanswered (\(error)): looking for launch \(launch)")
            guard let found = await findStarted(launch, on: host) else {
                throw StartFailure.mayHaveStarted(machine: machine ?? hostName)
            }
            terminal = found
        }
        // Started through `host` on `machine`: its address must be that machine's. A core that
        // ignored `on` would have started it on `host` itself; say so rather than pretend.
        if let machine, !terminal.address.hasPrefix(machine + "/") {
            boards[host]?.upsert(terminal)
            throw StartFailure.startedElsewhere(asked: machine, on: hostName)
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

    /// Probes under way, so a start and the New session form ask a machine once between them.
    private var platformProbes: [String: Task<Launch.Platform?, Never>] = [:]

    private static func platformKey(_ target: String) -> String { "newSession.platform." + target }

    /// Whether `host` is a Windows machine, so a new session starts in PowerShell rather than
    /// sh. The core doesn't say, so its shell is asked once (`Launch.platformProbe`). If it
    /// can't be asked, Unix: what every machine so far has been, and what the phone always
    /// assumed (not remembered, so the next start asks again). Throws only when cancelled.
    func platform(of host: String, machine: String? = nil) async throws -> Launch.Platform {
        let key = StartTarget(host: host, machine: machine).id
        if let known = platforms[key] { return known }
        guard let probe = platformProbe(of: host, machine: machine) else { return savedPlatform(key) ?? .unix }
        let answer = await probe.value
        try Task.checkCancellation()
        return answer ?? savedPlatform(key) ?? .unix
    }

    /// What the machine said in an earlier launch.
    private func savedPlatform(_ key: String) -> Launch.Platform? {
        (defaults.object(forKey: Self.platformKey(key)) as? Bool).map { $0 ? .windows : .unix }
    }

    /// The platform for a start, which doesn't sit through a slow probe: what the machine
    /// said before (this launch or an earlier one, so a Windows machine stays PowerShell),
    /// else Windows if a folder says so, else the probe's answer if it comes soon, else Unix
    /// (not remembered).
    private func startPlatform(of host: String, machine: String?, folders: [String]) async -> Launch.Platform {
        let key = StartTarget(host: host, machine: machine).id
        if let known = platforms[key] { return known }
        if let saved = savedPlatform(key) {
            // Asked again meanwhile, in case the name now belongs to another machine.
            _ = platformProbe(of: host, machine: machine)
            return saved
        }
        let probe = platformProbe(of: host, machine: machine)
        // The folder being sent comes first: a `/` path isn't Windows, whatever was seen before.
        if folders.first?.hasPrefix("/") != true,
           (folders + recentFolders(on: host, machine: machine)).contains(where: Launch.isWindowsPath) { return .windows }
        guard let probe else { return .unix }
        if let answer = await probe.value(within: .seconds(5)) { return answer ?? .unix }
        Diagnostics.note("\(host)'s platform is slow to answer: starting as Unix")
        return .unix
    }

    /// The probe under way for a machine, or a new one; nil without a connection. Its value is
    /// nil when the machine couldn't say.
    private func platformProbe(of host: String, machine: String?) -> Task<Launch.Platform?, Never>? {
        let key = StartTarget(host: host, machine: machine).id
        if let running = platformProbes[key] { return running }
        guard let client = calls[host] else { return nil }
        let probe = Task<Launch.Platform?, Never> {
            defer { platformProbes[key] = nil }
            let result: JSONValue
            do {
                var params: [String: JSONValue] = ["line": .string(Launch.platformProbe), "timeout": .number(10)]
                if let machine { params["on"] = .string(machine) }
                result = try await client.call("machine.exec", params, timeout: .seconds(15))
            } catch {
                Diagnostics.note("couldn't tell \(host)'s platform (\(describe(error))): assuming Unix")
                return nil
            }
            guard result["code"]?.number == 0 else {
                let why = result["timed_out"] == .bool(true) ? "timed out" : "exit \(result["code"]?.number.map { Int($0) } ?? -1)"
                Diagnostics.note("couldn't tell \(host)'s platform (probe \(why)): assuming Unix")
                return nil
            }
            let platform = Launch.platform(probeOutput: Discovery.execText(result, "stdout"))
            platforms[key] = platform
            defaults.set(platform == .windows, forKey: Self.platformKey(key))
            if platform == .windows { Diagnostics.note("\(host) is Windows: sessions start in PowerShell") }
            return platform
        }
        platformProbes[key] = probe
        return probe
    }

    // MARK: - Agents a machine has

    private static func installedKey(_ target: String) -> String { "newSession.installed." + target }
    private static func installedAtKey(_ target: String) -> String { "newSession.installedAt." + target }

    /// The agents (by key) a machine had when last asked, kept across launches so New session
    /// shows them at once; nil: never asked, or it couldn't say. Only ever adds chips
    /// (`NewSessionMenu.offered`), so an old answer does no harm.
    func knownInstalledAgents(on host: String, machine: String? = nil) -> Set<String>? {
        defaults.stringArray(forKey: Self.installedKey(StartTarget(host: host, machine: machine).id)).map(Set.init)
    }

    /// Which agents the machine's login shell can run (`command -v` in the shell agents start
    /// in), asked again when the sheet opens if the last answer is over ten minutes old, and
    /// not retried for ten minutes after a check that failed (`NewSessionMenu.shouldAsk`).
    /// Returns the freshest answer known; nil when there's none: a Windows machine (not asked),
    /// no connection, a check that never finished. Throws only when cancelled.
    func installedAgents(on host: String, machine: String? = nil) async throws -> Set<String>? {
        let key = StartTarget(host: host, machine: machine).id
        let answered = defaults.object(forKey: Self.installedAtKey(key)) as? Date
        guard NewSessionMenu.shouldAsk(now: Date(), answered: answered, failed: installedFailed[key]) else {
            return knownInstalledAgents(on: host, machine: machine)
        }
        guard try await platform(of: host, machine: machine) == .unix else {
            installedFailed[key] = Date()
            return nil
        }
        guard let client = calls[host] else { return knownInstalledAgents(on: host, machine: machine) }
        let commands = NewSessionMenu.agentCommands
        var params: [String: JSONValue] = ["line": .string(NewSessionMenu.installedCheckLine(commands)), "timeout": .number(20)]
        if let machine { params["on"] = .string(machine) }
        let result: JSONValue
        do {
            result = try await client.call("machine.exec", params, timeout: .seconds(25))
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            installedFailed[key] = Date()
            Diagnostics.note("couldn't ask \(host) for its agents (\(describe(error)))")
            return knownInstalledAgents(on: host, machine: machine)
        }
        try Task.checkCancellation()
        guard let found = NewSessionMenu.installed(commands, code: result["code"]?.number.map { Int($0) },
                                                   output: Discovery.execText(result, "stdout")) else {
            installedFailed[key] = Date()
            Diagnostics.note("\(host)'s agent check didn't finish or found none")
            return knownInstalledAgents(on: host, machine: machine)
        }
        let agents = NewSessionMenu.agents(withCommands: found)
        defaults.set(agents.sorted(), forKey: Self.installedKey(key))
        defaults.set(Date(), forKey: Self.installedAtKey(key))
        installedFailed[key] = nil
        return agents
    }

    /// When each machine's check last failed this launch: not retried for ten minutes.
    private var installedFailed: [String: Date] = [:]

    /// Each machine's home folder, once its shell has said (`home(of:)`).
    private var homes: [String: String] = [:]

    /// The home folder of `host` (or the machine it reaches, `machine`), as its own shell says
    /// (`FolderChoice.homeProbe`), so the New session form knows `/Users/k` is `~`. nil when it
    /// can't be asked or didn't say (not remembered, so the next form asks again).
    func home(of host: String, machine: String? = nil) async -> String? {
        let key = StartTarget(host: host, machine: machine).id
        if let known = homes[key] { return known }
        guard let platform = try? await platform(of: host, machine: machine), let client = calls[host] else { return nil }
        var params: [String: JSONValue] = ["line": .string(FolderChoice.homeProbe(platform)), "timeout": .number(10)]
        if let machine { params["on"] = .string(machine) }
        guard let result = try? await client.call("machine.exec", params, timeout: .seconds(15)),
              result["code"]?.number == 0,
              let home = FolderChoice.home(probeOutput: Discovery.execText(result, "stdout")) else {
            Diagnostics.note("couldn't tell \(machine ?? host)'s home folder")
            return nil
        }
        homes[key] = home
        return home
    }

    /// The folders a start target's terminals are in, live first, then the most recent
    /// (`FolderChoice.machineFolders`): its own core's, or through `host` those of `machine`.
    func recentFolders(on host: String, machine: String? = nil) -> [String] {
        FolderChoice.machineFolders(boards[host].map { Array($0.terminals.values) } ?? [], on: machine)
    }

    // MARK: - Finding more machines

    /// Each connected machine's `machine.list` names, as last asked (on connecting).
    private var knownBy: [String: [String]] = [:]

    /// Machines a connected core knows that this phone hasn't added, by the machine that knows
    /// them (`Discovery.unadded`): offered at the top of the list and in the machines menu.
    var discoverable: [(via: String, names: [String])] {
        guard !isDemo else { return [] }
        let added = machines.map(\.host)
        return knownBy.keys.sorted().compactMap { via in
            guard links[via] == .live else { return nil }
            let names = Discovery.unadded(known: knownBy[via] ?? [], addedHosts: added, addedCores: Array(coreNames.values),
                                          via: via, viaCore: coreNames[via])
            return names.isEmpty ? nil : (via, names)
        }
    }

    /// Each connected machine's `machine.list` entries, as last asked: what removing a Mac can
    /// offer to unlink (`unlinkOffer`).
    private var listedBy: [String: [Unlink.Entry]] = [:]

    // MARK: - Unlinking a removed Mac in Herdr

    /// Each machine's core id as its own `hello` last said it, kept across launches: a Mac's push
    /// and removal state is kept by it (`MacKey`), and unlinking finds the removed Mac in other
    /// Macs' `machine.list` by it (names and hostnames can collide).
    private var knownCoreIDs = (ModelDefaults.building.dictionary(forKey: AppModel.knownCoreIDsKey) as? [String: String]) ?? [:] {
        didSet { defaults.set(knownCoreIDs, forKey: Self.knownCoreIDsKey) }
    }
    private static let knownCoreIDsKey = "unlink.knownCoreIDs.v1"

    /// What removing `host` can offer to unlink it from in Herdr, or nil: its core name isn't known,
    /// it's still on the phone under another address, or no connected remaining Mac has it added.
    func unlinkOffer(for host: String) -> Unlink.Offer? {
        let remaining = machines.map(\.host).filter { $0 != host }
        guard case .remove(let core) = Unpair.coreDecision(removing: host, knownCores: knownCores, knownIDs: knownCoreIDs,
                                                           remaining: remaining) else { return nil }
        let labels = Dictionary(uniqueKeysWithValues: remaining.map { ($0, coreLabel($0)) })
        return Unlink.offer(Unlink.Identity(core: core, id: knownCoreIDs[host], address: host), remaining: remaining, lists: listedBy,
                            labels: labels, connected: Set(remaining.filter { calls[$0] != nil }), ids: knownCoreIDs)
    }

    /// Confirmed unlinks not finished, by the removed Mac's key (`Identity.key`), kept across
    /// launches so a suspended or killed app never loses the choice. Retried on each connect to a
    /// target.
    private(set) var pendingUnlinks: [String: Unlink.Pending] = AppModel.loadPendingUnlinks() {
        didSet { savePendingUnlinks(pendingUnlinks) }
    }
    private static let pendingUnlinksKey = "unlink.pending.v2"

    private func savePendingUnlinks(_ pending: [String: Unlink.Pending]) {
        defaults.set(try? JSONEncoder().encode(pending), forKey: Self.pendingUnlinksKey)
    }

    /// On the first launch of this build, the unlinks stored by core name before it, by key
    /// (`Unlink.migratePending`: none dropped), saved under the new key at once.
    private static func loadPendingUnlinks() -> [String: Unlink.Pending] {
        let defaults = ModelDefaults.building
        let present = defaults.object(forKey: pendingUnlinksKey) != nil
        if let data = defaults.data(forKey: pendingUnlinksKey),
           let pending = try? JSONDecoder().decode([String: Unlink.Pending].self, from: data) { return pending }
        let old = defaults.data(forKey: "unlink.pending.v1")
            .flatMap { try? JSONDecoder().decode([String: Unlink.Pending].self, from: $0) } ?? [:]
        let migrated = Unlink.migratePending(old)
        // Only when the new key is absent: an unreadable newer list is never written over.
        if present {
            Diagnostics.note("unlink: couldn't read the pending unlinks; using the list from before core ids for now")
        } else {
            defaults.set(try? JSONEncoder().encode(migrated), forKey: Self.pendingUnlinksKey)
        }
        return migrated
    }

    /// A pending unlink in the machines menu: its key, and its removed Mac's name for text.
    struct PendingUnlinkRef: Hashable, Identifiable {
        var key: String
        var name: String
        var id: String { key }
    }

    /// The machines menu's lines for unlinks still to do.
    var pendingUnlinkLines: [String] {
        pendingUnlinks.keys.sorted().compactMap { key in pendingUnlinks[key].map { Unlink.pendingLine($0, blockedBy: recordBlockers[key]) } }
    }

    /// What finished unlinks did, this visit, until the person clears them from the machines menu.
    private(set) var unlinkLines: [String] = []
    func clearUnlinkLines() { unlinkLines = [] }

    private func reportUnlink(_ line: String) {
        Diagnostics.note("unlink: " + line)
        if !unlinkLines.contains(line) { unlinkLines.append(line) }
    }

    /// The person confirmed `offer` while removing its Mac: kept until done. It waits until this
    /// phone's push record on the removed Mac is deleted (`unlinkRecordDeleted`), since once the
    /// targets forget it they can't reach it to delete the record.
    private func confirmUnlink(_ offer: Unlink.Offer) {
        // Only Macs still on the phone: one removed since the dialog can't be asked.
        let targets = offer.targets.filter { t in machines.contains { $0.host == t.via } }
        for gone in offer.targets where !targets.contains(gone) {
            reportUnlink(Unlink.line(offer.core, on: gone.label, .viaRemoved))
        }
        guard !targets.isEmpty else {
            pendingUnlinks[offer.who.key] = nil
            return
        }
        pendingUnlinks[offer.who.key] = Unlink.Pending(who: offer.who, targets: targets, waitingForRecord: true)
        Diagnostics.note("unlink: \(offer.core) from \(Unlink.list(targets.map(\.label))) once its push record is deleted")
    }

    /// The menu's way out of a wait that may never end (nothing reaches the removed Mac any more):
    /// unlink now, leaving this phone's record on it if it's still there.
    func unlinkNow(_ key: String) {
        guard var pending = pendingUnlinks[key], pending.waitingForRecord else { return }
        pending.waitingForRecord = false
        pendingUnlinks[key] = pending
        let core = pending.who.core
        reportUnlink("Unlinking \(core) now without waiting; this phone's push record on \(core) may remain there.")
        for via in Set(pending.targets.map(\.via)) where calls[via] != nil { scheduleUnlinks(via: via) }
    }

    /// The menu's Cancel: the pending unlink is dropped; it stays linked where it wasn't done yet.
    func cancelUnlink(_ key: String) {
        guard let pending = pendingUnlinks.removeValue(forKey: key) else { return }
        for target in pending.targets {
            reportUnlink(Unlink.cancelLine(pending.who.core, on: target.label, inFlight: unlinkInFlight.contains(Self.flightKey(key, target))))
        }
    }

    /// Unlinks whose `machine.rm` has been sent and not answered yet (`key|via`).
    private var unlinkInFlight: Set<String> = []
    private static func flightKey(_ key: String, _ target: Unlink.Target) -> String { key + "|" + target.via }

    /// A removal's outcome to show at once (an alert), not only in the menu: removing a Mac that
    /// can't be told from another one named the same (`Unpair.unsureLine`).
    var removalNotice: String?

    /// Entries registration skipped only because they may be a removed Mac, by hub, for the menu.
    private(set) var registrationSkipped: [String: [String]] = [:]
    var registrationSkippedLines: [String] { registrationSkipped.keys.sorted().flatMap { registrationSkipped[$0] ?? [] } }

    /// Pending unlinks still waiting on their push record, for the menu's "Unlink now anyway".
    var unlinksWaitingForRecord: [PendingUnlinkRef] {
        pendingUnlinks.keys.sorted().compactMap { key in
            pendingUnlinks[key].flatMap { $0.waitingForRecord ? PendingUnlinkRef(key: key, name: $0.who.core) : nil }
        }
    }
    var pendingUnlinkRefs: [PendingUnlinkRef] {
        pendingUnlinks.keys.sorted().compactMap { key in pendingUnlinks[key].map { PendingUnlinkRef(key: key, name: $0.who.core) } }
    }

    /// This phone's record on removed Mac `key` is deleted: its unlink can go ahead.
    private func unlinkRecordDeleted(_ key: String) {
        guard var pending = pendingUnlinks[key], pending.waitingForRecord else { return }
        pending.waitingForRecord = false
        pendingUnlinks[key] = pending
        for via in Set(pending.targets.map(\.via)) where calls[via] != nil { scheduleUnlinks(via: via) }
    }

    /// `host` left the phone: unlinks waiting to run on it can't any more.
    private func dropUnlinkTargets(via host: String) {
        for key in pendingUnlinks.keys.sorted() {
            guard var pending = pendingUnlinks[key], let target = pending.targets.first(where: { $0.via == host }) else { continue }
            pending.targets.removeAll { $0.via == host }
            pendingUnlinks[key] = pending.targets.isEmpty ? nil : pending
            reportUnlink(Unlink.line(pending.who.core, on: target.label, .viaRemoved))
        }
    }

    /// Runs the unlinks due on `host`, in its push queue (after its record cleanup).
    private func scheduleUnlinks(via host: String) {
        guard !isDemo else { return }
        guard pendingUnlinks.values.contains(where: { !$0.waitingForRecord && $0.targets.contains { $0.via == host } }) else { return }
        enqueuePush(host) { await self.runUnlinks(via: host); return true }
    }

    private func runUnlinks(via host: String) async {
        var asked = false
        for first in pendingUnlinks.keys.sorted() {
            guard let pending = pendingUnlinks[first], !pending.waitingForRecord,
                  let target = pending.targets.first(where: { $0.via == host }) else { continue }
            asked = true
            let core = pending.who.core
            let (outcome, sent) = await unlinkOne(key: first, target)
            // Its key may have moved from name to id meanwhile (`attachID`).
            let key = currentKey(first)
            // Added back, cancelled or the target removed meanwhile: a call already sent still
            // reports what really happened.
            guard var now = pendingUnlinks[key], now.targets.contains(target) else {
                if Unlink.reportAfterCancel(sent: sent) { reportUnlink(Unlink.line(core, on: target.label, outcome)) }
                continue
            }
            if outcome.retry {
                Diagnostics.note("unlink: " + Unlink.line(core, on: target.label, outcome))
                continue
            }
            now.targets.removeAll { $0 == target }
            pendingUnlinks[key] = now.targets.isEmpty ? nil : now
            reportUnlink(Unlink.line(core, on: target.label, outcome))
        }
        if asked { await refreshKnown(host) }
    }

    /// One target's unlink, and whether `machine.rm` was sent.
    /// `key` is resolved again (`currentKey`) after every wait: an id learned meanwhile moves it.
    private func unlinkOne(key: String, _ target: Unlink.Target) async -> (Unlink.Outcome, sent: Bool) {
        guard let client = calls[target.via] else { return (.notReachable, false) }
        let entries: [Unlink.Entry]
        do {
            // Asked afresh: what the dialog saw may have changed since.
            entries = Unlink.entries(machineList: try await client.call("machine.list", [:]))
        } catch {
            return (Unlink.outcome(of: error, sentRemove: false), false)
        }
        // A core that ignores `ssh_only` is only a risk where it has network members.
        var takesSSHOnly = true
        if Unlink.hasNetworkMembers(entries) {
            do {
                takesSSHOnly = Unlink.takesSSHOnly(discover: try await client.call("rpc.discover", [:], timeout: .seconds(20)))
            } catch {
                switch Unlink.discoverFailure(error) {
                case .olderCore: takesSSHOnly = false // no rpc.discover at all: older still
                case .refused: return (.checkRefused, false)
                case .retry: return (.notReachable, false) // try again on the next connect
                }
            }
        }
        let key = currentKey(key)
        guard let who = pendingUnlinks[key]?.who else { return (.cancelled, false) }
        switch Unlink.decide(entries, who, takesSSHOnly: takesSSHOnly) {
        case .skip(let outcome):
            return (outcome, false)
        case .remove(let name):
            // Checked again right before: added back or cancelled meanwhile, it's never unlinked.
            guard removedKeys.contains(key), pendingUnlinks[key]?.targets.contains(target) == true else { return (.cancelled, false) }
            let flight = Self.flightKey(key, target)
            unlinkInFlight.insert(flight)
            defer { unlinkInFlight.remove(flight) }
            do {
                // `ssh_only`: never a network member (that would revoke it for the whole network).
                _ = try await client.call("machine.rm", ["machine": .string(name), "ssh_only": .bool(true)], timeout: .seconds(20))
                return (.unlinked, true)
            } catch {
                return (Unlink.outcome(of: error, sentRemove: true), true)
            }
        }
    }

    /// Each connected machine's machines whose line is down (`Reach.away`), with since when.
    private(set) var awayVia: [String: [String: Date]] = [:] {
        // A relayed machine's line coming or going changes which copies are current.
        didSet { prunePromptsSeen() }
    }
    /// Connected machines whose `machine.list` (so `awayVia`) has been read on this connection.
    /// Until then their relayed copies may be frozen without the phone knowing, so they don't
    /// judge seen prompts. Cleared on each connect and disconnect.
    private var awayReadThisConnect: Set<String> = [] {
        didSet { if awayReadThisConnect != oldValue { prunePromptsSeen() } }
    }
    private var knownReadAt: [String: Date] = [:]
    /// How often a connected core is asked again which of its machines are up.
    static let knownEvery: TimeInterval = 20

    /// Asks a connected machine which machines it knows (for `discoverable`) and which of them
    /// are away (for `offlineSince`): on connecting, then every `knownEvery`.
    func refreshKnown(_ host: String) async {
        knownReadAt[host] = Date()
        guard let client = calls[host] else { return }
        let list: JSONValue
        do {
            list = try await client.call("machine.list", [:])
        } catch {
            // A core without `machine.list` (an older one) or that refuses it to this phone:
            // nothing will say a relayed line is down, so its relayed copies count as they are.
            // Anything else is asked again in `knownEvery`, keeping what was read before.
            if Reach.machineListUnsupported(error) { linesUnknowable(host, client) }
            return
        }
        // An answer without the list: asked again too.
        guard case .array(let entries)? = list["machines"] else { return }
        knownBy[host] = entries.compactMap { $0["name"]?.string }
        noteList(host, Unlink.entries(machineList: list))
        let away = Reach.away(machineList: list)
        if awayVia[host] != away { awayVia[host] = away }
        // Still this connection's answer (not one that dropped while asking).
        if calls[host] === client { awayReadThisConnect.insert(host) }
    }

    /// This connection's core can't say which relayed lines are down: none are known to be,
    /// and the read counts as done, so its relayed copies judge seen prompts.
    private func linesUnknowable(_ host: String, _ client: FramedClient) {
        guard calls[host] === client else { return }
        if awayVia[host] != [:] { awayVia[host] = [:] }
        awayReadThisConnect.insert(host)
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
