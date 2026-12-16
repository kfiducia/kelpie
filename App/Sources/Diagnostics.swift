import Foundation
import os

/// A short log in Library/herdr-diagnostics.log (and the unified log), so a
/// development build can be checked from the Mac with `devicectl device copy from`.
/// Never write secrets here.
enum Diagnostics {
    private static let logger = Logger(subsystem: "com.kfiducia.kelpie", category: "app")
    private static let queue = DispatchQueue(label: "herdr.diagnostics")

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
}
