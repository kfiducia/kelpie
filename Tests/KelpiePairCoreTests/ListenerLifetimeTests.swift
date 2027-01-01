import Darwin
import Foundation
import Testing
@testable import KelpiePairCore

/// The listener's fd and the key-file lock, from the whole-branch review: a late poller must never
/// accept on a closed (and reused) fd number, and expiry must never rewrite without the lock.
@Suite struct ListenerLifetimeTests {
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ s: String) { lock.withLock { list.append(s) } }
        var items: [String] { lock.withLock { list } }
    }

    /// A poller that is late (it registered, then was held up past the old 250 ms grace) keeps
    /// the listener open: `cleanup` returns only after it has left, so the next pairing, which
    /// may get the same fd number, gets its own connection and the old poller gets nothing.
    @Test func cleanupWaitsForALatePollerBeforeTheFdCanBeReused() throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        let entered = Flag()
        pairing.beforeAccept = {
            entered.set()
            usleep(600_000)
        }
        let log = Log()
        let pollerDone = DispatchSemaphore(value: 0)
        let poller = Thread {
            let fd = pairing.acceptOnListener(milliseconds: 1_000)
            log.add(fd == nil ? "late poller got nothing" : "late poller accepted")
            if let fd { close(fd) }
            pollerDone.signal()
        }
        poller.start()
        while !entered.isSet { usleep(5_000) }

        pairing.cleanup()
        log.add("cleanup returned")
        #expect(log.items == ["late poller got nothing", "cleanup returned"], "the listener outlived the poller")
        #expect(pairing.acceptOnListener(milliseconds: 0) == nil, "no poll starts once the socket is closing")

        // A newer pairing, likely on the same fd number, with a phone connecting to it.
        let next = try Pairing.start(.test(home))
        defer { next.cleanup() }
        let phone = try #require(try UnixSocket.connect(to: next.socketPath))
        defer { close(phone) }
        #expect(pollerDone.wait(timeout: .now() + 5) == .success)
        let accepted = try #require(next.acceptOnListener(milliseconds: 2_000), "the new pairing gets its own connection")
        close(accepted)
        #expect(log.items == ["late poller got nothing", "cleanup returned"])
    }

    /// `serve` and the turn-away thread both go through the same gate: after the first
    /// connection the turn-away thread polls too, and cleanup still waits for it.
    @Test func cleanupWaitsForTheTurnAwayThread() throws {
        let home = try TempHome()
        let pairing = try Pairing.start(.test(home))
        let polls = Log()
        pairing.beforeAccept = {
            polls.add("poll")
            usleep(300_000)
        }
        pairing.startTurningAwayLaterConnections()
        while polls.items.isEmpty { usleep(5_000) }
        let started = Date()
        pairing.cleanup()
        // It waited for the poll in flight (300 ms of delay plus up to 200 ms in accept).
        #expect(Date().timeIntervalSince(started) >= 0.1)
        let count = polls.items.count
        usleep(500_000)
        #expect(polls.items.count == count, "no poll after cleanup")
    }

    /// The key-file lock can't be taken (here: something that isn't a directory is in its
    /// place): expiry ends the code without rewriting authorized_keys, and says why.
    @Test func expiryWithoutTheLockDoesNotRewrite() throws {
        let home = try TempHome()
        try home.write("ssh-ed25519 KEEP someone@else\n")
        let clock = TestClock()
        let pairing = try Pairing.start(.test(home, clock: clock))
        defer { pairing.cleanup() }
        let before = home.read()
        #expect(FileManager.default.createFile(atPath: home.paths.lockDir, contents: Data()))
        clock.advance(121)
        #expect(pairing.expireIfUnused())
        #expect(pairing.isUsed)
        #expect(home.read() == before, "not rewritten without the lock")
        #expect(pairing.lineRemovalError != nil)
        #expect(!pairing.expireIfUnused(), "expires once")

        // With the lock back, cleanup removes the line.
        unlink(home.paths.lockDir)
        pairing.cleanup()
        #expect(home.lines() == ["ssh-ed25519 KEEP someone@else"])
    }
}
