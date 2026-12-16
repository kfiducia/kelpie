#if os(macOS)
import Foundation

/// Runs a command that speaks `hc connect` on stdin/stdout — `hc connect` itself,
/// or `ssh box hc connect` — for development and tests on the Mac.
/// The phone uses an SSH channel instead (iOS can't start processes).
public final class ProcessTransport: LineTransport, ByteTransport, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    /// Raw stdout as it arrives. Read this or `lines`, not both.
    public let chunks: AsyncThrowingStream<Data, Error>
    public var lines: AsyncThrowingStream<Data, Error> { LineSplitter.lines(of: chunks) }

    public init(arguments: [String] = ["hc", "connect"]) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let (chunks, sink) = AsyncThrowingStream<Data, Error>.makeStream()
        self.chunks = chunks
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                sink.finish()
            } else {
                sink.yield(data)
            }
        }
        try process.run()
    }

    public func send(_ line: Data) async throws {
        try await write(line + Data([0x0A]))
    }

    public func write(_ bytes: Data) async throws {
        try input.fileHandleForWriting.write(contentsOf: bytes)
    }

    public func close() async {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }
}
#endif
