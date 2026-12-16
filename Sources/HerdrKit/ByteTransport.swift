import Foundation

/// A byte pipe to `hc connect`, for framed mode: raw stdout chunks in, raw bytes out.
public protocol ByteTransport: Sendable {
    /// Every chunk the core writes, in order. Ends when the connection closes.
    var chunks: AsyncThrowingStream<Data, Error> { get }
    func write(_ bytes: Data) async throws
    func close() async
}

enum LineSplitter {
    /// Splits a chunk stream into lines (without the newline), dropping empty ones.
    static func lines(of chunks: AsyncThrowingStream<Data, Error>) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var pending = Data()
                do {
                    for try await chunk in chunks {
                        pending.append(chunk)
                        while let newline = pending.firstIndex(of: 0x0A) {
                            let line = pending[pending.startIndex..<newline]
                            if !line.isEmpty { continuation.yield(Data(line)) }
                            pending.removeSubrange(pending.startIndex...newline)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
