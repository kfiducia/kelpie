import Foundation
import HerdrKit
import os

/// A short log in Library/herdr-diagnostics.log (and the unified log), so a
/// development build can be checked from the Mac with `devicectl device copy from`.
/// Never write secrets here.
enum Diagnostics {
    private static let logger = Logger(subsystem: "com.kfiducia.kelpie", category: "app")
    private static let queue = DispatchQueue(label: "herdr.diagnostics")

    /// A refused Approve with the masked shape of the screen it read, in
    /// Library/herdr-refusals.log only: never the unified log or stderr.
    static func refused(_ refusal: ApproveRefusal) {
        note("approve refused: see herdr-refusals.log")
        let entry = ISO8601DateFormatter().string(from: Date()) + " " + refusal.text
        queue.async { refusals?.append(entry) }
    }

    static func clearRefusals() {
        queue.async { refusals?.clear() }
    }

    private static var refusals: RefusalLog? {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            .map { RefusalLog(url: $0.appendingPathComponent("herdr-refusals.log")) }
    }

    static func note(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        let line = ISO8601DateFormatter().string(from: Date()) + " " + message + "\n"
        FileHandle.standardError.write(Data(("herdr: " + line).utf8))
        queue.async {
            guard let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
            let url = lib.appendingPathComponent("herdr-diagnostics.log")
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    /// A note that can come in bursts (a size change, the keyboard): at most 10 every 5 seconds
    /// per `kind` (`NoteBurst`), so a loop shows in the log without filling it.
    static func burst(_ kind: String, _ message: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let (write, holding, held) = bursts.withLock { all in
            var b = all[kind] ?? NoteBurst()
            defer { all[kind] = b }
            return b.allow(now: now)
        }
        if held > 0 { note("\(kind): \(held) more held back") }
        if holding { note("\(kind): over 10 in 5 s, holding the rest back") }
        if write { note(message) }
    }

    private static let bursts = OSAllocatedUnfairLock<[String: NoteBurst]>(initialState: [:])
}

/// Writes a note when the main thread stops answering for two seconds or more, again every ten
/// while it stays stuck, and when it comes back (`StallDetector`). A freeze then shows in the
/// diagnostics log with its start time, after the notes of what led up to it.
enum StallWatch {
    private static let queue = DispatchQueue(label: "kelpie.stall-watch", qos: .utility)
    // Both only ever touched on `queue`.
    nonisolated(unsafe) private static var detector = StallDetector()
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?

    /// Starts watching; once per launch.
    @MainActor static func start() {
        queue.async {
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(100))
            t.setEventHandler(handler: tick)
            timer = t
            t.resume()
        }
    }

    /// On `queue`.
    private static func tick() {
        let (number, event) = detector.tick(now: ProcessInfo.processInfo.systemUptime)
        if let event { report(event) }
        guard let number else { return }
        DispatchQueue.main.async {
            let ran = ProcessInfo.processInfo.systemUptime
            queue.async {
                if let event = detector.beat(number, now: ran) { report(event) }
            }
        }
    }

    private static func report(_ event: StallDetector.Event) {
        switch event {
        case .stalled(let s): Diagnostics.note("main thread stuck for \(String(format: "%.1f", s)) s")
        case .stillStalled(let s): Diagnostics.note("main thread still stuck, \(String(format: "%.1f", s)) s")
        case .recovered(let s): Diagnostics.note("main thread back after \(String(format: "%.1f", s)) s")
        }
    }
}
