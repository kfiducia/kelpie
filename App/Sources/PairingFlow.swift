import HerdrKit
import SwiftUI
import UIKit

/// A QR pairing in progress (design: HEA9 section 5). The decisions and words live in HerdrKit
/// (`PairingClient`, `PairingPlan`, `PairingScreen`); this holds where the screen is.
struct PairingState {
    enum Stage: Equatable {
        /// "Add studio (person@...)? The code expires in 1:32." with Pair.
        case review
        /// The same machine is stored under other addresses: replace those entries, or cancel.
        /// `after` is the address that answered when this is asked after `OK`.
        case askReplace(hosts: [String], message: String, after: String?)
        /// Connecting to an address, or waiting for the machine to hold the offer.
        case working(String)
        /// The code to type on the machine.
        case confirm(UInt32)
        /// The machine was added on this phone: logging in with this phone's own key.
        case finishing
        /// Added on the phone. `connected`: the first real login worked ("Paired with studio").
        case finished(message: String, host: String, connected: Bool)
        /// Stopped; nothing (more) is added on the phone.
        case stopped(String)
    }

    /// This run: every write from a task checks it still owns the pairing it started.
    let id = UUID()
    let code: PairingCode
    var stage: Stage
    /// Entries the person agreed to replace.
    var replacing: [String] = []
    /// Started from the empty state: keep that screen up until the person is done here.
    let fromEmpty: Bool
    /// The machine said `OK`: it holds this phone's key, whatever happens on the phone next.
    var keyOnMachine = false

    var showsCode: Bool { if case .confirm = stage { true } else { false } }
    var isRunning: Bool {
        switch stage {
        case .working, .confirm, .finishing: true
        default: false
        }
    }
}

extension AppModel {
    enum PairingStop { case cancelled, leftScreen }

    /// A scanned or pasted code: check it against the machines already here, then show what will
    /// happen. Never in the demo.
    func beginPairing(_ code: PairingCode) {
        guard !isDemo else { code.discardSeed(); return }
        cancelPairing(because: .cancelled)
        var state = PairingState(code: code, stage: .review, fromEmpty: machines.isEmpty)
        if keyLost {
            // A key that can never be opened again would be enrolled for nothing: refuse before
            // anything reaches the machine.
            code.discardSeed()
            state.stage = .stopped(Self.lostKeyWords)
        } else {
            switch PairingScreen.step(PairingPlan(existing: machines, coreIDs: coreIDsByHost, code: code), name: code.name) {
            case .proceed: break
            case .refuse(let message):
                code.discardSeed()
                state.stage = .stopped(message)
            case .askReplace(let hosts, let message):
                state.stage = .askReplace(hosts: hosts, message: message, after: nil)
            }
        }
        pairing = state
    }

    static let lostKeyWords = "This phone's key can't be opened any more, so a machine couldn't use it. Make a new key "
        + "(Add a machine, Enter by hand, Make a new key), then pair again."

    /// The person chose to replace the entries `askReplace` named.
    func replaceAndContinue() {
        guard var state = pairing, case .askReplace(let hosts, _, let after) = state.stage else { return }
        state.replacing = hosts
        state.stage = after == nil ? .review : .working("Adding \(state.code.name)...")
        pairing = state
        if let after {
            let run = state.id
            pairingTask = Task { await finishPairing(at: after, run: run) }
        }
    }

    /// Cancel on the replace question: after `OK` the machine holds the key, so say so.
    func declineReplace() {
        guard let state = pairing, case .askReplace(_, _, let after) = state.stage, after != nil else {
            return closePairing()
        }
        pairingStage(.stopped(Self.notAddedHere(state.code.name)), run: state.id)
    }

    static func notAddedHere(_ name: String) -> String {
        "\(name) added this phone's key, but it wasn't added here. Pair again to add it."
    }

    /// Pair: the bootstrap login, the offer, the code to type, then adding the machine.
    func startPairing() {
        guard let state = pairing, state.stage == .review, pairingTask == nil else { return }
        let code = state.code, run = state.id
        pairingTask = Task { await runPairing(code, run: run) }
    }

    /// Whether the running task still owns pairing `run`: not cancelled, and nothing replaced it.
    private func owns(_ run: UUID) -> Bool {
        !Task.isCancelled && pairing?.id == run
    }

    private func runPairing(_ code: PairingCode, run: UUID) async {
        defer { if owns(run) { pairingTask = nil } }
        guard !keyLost else { return stopPairing(code, Self.lostKeyWords, run: run) }
        pairingStage(.working("Getting this phone's key ready..."), run: run)
        if publicKeyLine == nil {
            // The public lines need no Face ID.
            let line = await Task.detached { () -> String? in
                try? KeyStore.ensureKey()
                return KeyStore.publicKeyLine
            }.value
            publicKeyLine = line
        }
        guard owns(run) else { return }
        guard let lines = publicKeyLine else { return stopPairing(code, PairingFailure.keyNotReady.message(name: code.name), run: run) }
        let client: PairingClient
        do {
            client = try PairingClient(code: code, publicLines: lines, phoneName: UIDevice.current.name, deviceName: UIDeviceName.current)
        } catch {
            return stopPairing(code, PairingFailure.keyNotReady.message(name: code.name), run: run)
        }
        // Progress in order, on the main actor, from one consumer.
        let (progress, report) = AsyncStream<PairingClient.Progress>.makeStream()
        let shown = Task { @MainActor [weak self] in
            for await step in progress {
                guard let self, self.pairing?.id == run, self.pairing?.isRunning == true else { continue }
                switch step {
                case .connecting(let address): self.pairingStage(.working("Connecting to \(address)..."), run: run)
                case .offered: self.pairingStage(.working("Waiting for \(code.name)..."), run: run)
                case .confirm(let sas, _): self.pairingStage(.confirm(sas), run: run)
                }
            }
        }
        let result: Result<PairingClient.Paired, Error>
        do {
            result = .success(try await client.run { report.yield($0) })
        } catch {
            result = .failure(error)
        }
        report.finish()
        // The machine holds the key from `OK` on: say so before the hop below, so a stop in that
        // moment doesn't report "Nothing was added".
        if case .success = result, pairing?.id == run { pairing?.keyOnMachine = true }
        await shown.value
        guard owns(run) else { return }
        switch result {
        case .success(let paired):
            Diagnostics.note("pairing: OK from \(paired.address), \(paired.added) line(s) added")
            // Again, now that the address is known.
            let plan = PairingPlan(existing: machines, coreIDs: coreIDsByHost, code: code, address: paired.address)
            switch PairingScreen.step(plan, name: code.name) {
            case .proceed:
                await finishPairing(at: paired.address, run: run)
            case .refuse(let message):
                pairingStage(.stopped("\(code.name) added this phone's key, but nothing was added here: " + message), run: run)
            case .askReplace(let hosts, let message):
                if Set(hosts).isSubset(of: pairing?.replacing ?? []) {
                    await finishPairing(at: paired.address, run: run)
                } else {
                    pairingStage(.askReplace(hosts: hosts, message: message, after: paired.address), run: run)
                }
            }
        case .failure(is CancellationError):
            // Said by whoever cancelled.
            break
        case .failure(let failure as PairingFailure):
            if case .hostKeyMismatch(let address, let expected, let got) = failure {
                // The address and both keys, never the seed or the code.
                Diagnostics.note("pairing: host key mismatch at \(address): code says \(expected), server presented \(got)")
            } else {
                Diagnostics.note("pairing failed: \(failure)")
            }
            stopPairing(code, failure.message(name: code.name), run: run)
        case .failure(let error):
            stopPairing(code, "Pairing with \(code.name) failed: \(error.localizedDescription)", run: run)
        }
    }

    /// `OK`, and the plan agrees: add the machine as the address that answered, then the first
    /// real login, and "Paired" only once that works.
    private func finishPairing(at answered: String, run: UUID) async {
        defer { if owns(run) { pairingTask = nil } }
        guard owns(run), let state = pairing else { return }
        let code = state.code
        let plan = PairingPlan(existing: machines.filter { !state.replacing.contains($0.host) }, coreIDs: coreIDsByHost,
                               code: code, address: answered)
        let host: String
        switch plan {
        case .reEnroll(let stored):
            // Same machine, same key: nothing changes on the phone, beyond the entries replaced.
            for old in state.replacing where old != stored { remove(old) }
            host = stored
        case .add(let stored):
            for old in state.replacing where old != stored { remove(old) }
            host = stored
            add(MachineAddress(host: host, port: code.port, user: code.user, hostKey: code.hostKey))
        case .refuseDifferentKey, .warnDuplicate:
            // Only if the machines changed under the screen; nothing is removed.
            return pairingStage(.stopped("\(code.name) added this phone's key, but the machines on this phone changed "
                                         + "meanwhile, so it wasn't added here. Pair again."), run: run)
        }
        pairingStage(.finishing, run: run)
        let lastErrorBefore = lastError
        await connectAll()
        guard owns(run) else { return }
        let settled = await waitUntil(ReconnectPolicy.connectLimit + .seconds(5)) {
            if case .failed = self.links[host] { return true }
            return self.links[host] == .live || self.locked
        }
        guard owns(run) else { return }
        let login: PairingScreen.FirstLogin
        if links[host] == .live {
            login = .connected
        } else if locked {
            // Face ID declined, or the key wouldn't open: the existing key messages say which.
            let words = lastError != lastErrorBefore ? lastError : nil
            if words != nil { lastError = nil }
            login = .keyProblem(words)
        } else if let error = connectErrors[host] {
            login = (error as? SSHError) == .notAuthorized ? .notAuthorized : .failed(failures[host] ?? error.localizedDescription)
        } else {
            login = settled ? .failed(failures[host] ?? "it didn't connect") : .timedOut
        }
        Diagnostics.note("pairing: first login to \(host): \(login)")
        pairingStage(.finished(message: login.message(name: code.name), host: host, connected: login == .connected), run: run)
    }

    /// Stops the pairing: the task, the channel (the machine takes it as declined) and the seed.
    func cancelPairing(because why: PairingStop) {
        pairingTask?.cancel()
        pairingTask = nil
        guard let state = pairing else { return }
        state.code.discardSeed()
        let name = state.code.name
        switch (why, state.stage) {
        case (.cancelled, _):
            pairing = nil
        case (.leftScreen, .finishing):
            pairing?.stage = .stopped("\(name) was added. It connects when you come back to Kelpie.")
        case (.leftScreen, .review), (.leftScreen, .askReplace), (.leftScreen, .working), (.leftScreen, .confirm):
            pairing?.stage = .stopped(state.keyOnMachine
                ? Self.notAddedHere(name)
                : "Pairing stopped because Kelpie left the screen. Nothing was added. Decline on the machine, then run kelpie-pair again.")
        case (.leftScreen, _):
            break
        }
    }

    /// The person is done with the pairing screen.
    func closePairing() {
        cancelPairing(because: .cancelled)
    }

    private func stopPairing(_ code: PairingCode, _ message: String, run: UUID) {
        code.discardSeed()
        pairingStage(.stopped(message), run: run)
    }

    /// Writes the stage only for the run that is still current and not cancelled.
    private func pairingStage(_ stage: PairingState.Stage, run: UUID) {
        guard owns(run) else { return }
        pairing?.stage = stage
    }
}
