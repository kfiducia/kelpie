import Foundation
import Security

/// Secret key material in one heap buffer this type owns, zeroed with `memset_s` when it is
/// wiped or freed.
///
/// Swift's `Data` and `[UInt8]` are copy-on-write values: the runtime may copy them, and when the
/// last copy dies its memory goes back to the allocator with the secret still in it. This type
/// is a class (copies of a reference share the one buffer), never resizes, and only lends its
/// bytes out through scoped `withUnsafeBytes` calls, so the secret lives in exactly one place
/// that is cleared when the last owner lets go.
///
/// What it can't promise: bytes copied out of the closure by the caller, or copies made by
/// whatever the bytes are handed to (CryptoKit, the Keychain), are not tracked.
public final class SecretBytes: @unchecked Sendable {
    // @unchecked: outside HerdrKit the buffer is read-only (scoped `withUnsafeBytes`); the only
    // writers, `withUnsafeMutableBytes` and `wipe()`, are internal and used by HerdrKit code that
    // owns the instance before sharing it (or by deinit, when no one else can hold it).
    private let buffer: UnsafeMutableRawBufferPointer

    public var count: Int { buffer.count }

    /// `count` zero bytes.
    public init(count: Int) {
        precondition(count >= 0)
        buffer = .allocate(byteCount: max(count, 0), alignment: 16)
        buffer.initializeMemory(as: UInt8.self, repeating: 0)
    }

    /// A copy of `bytes`. The caller still owns (and should wipe) the source.
    public init(copying bytes: some ContiguousBytes) {
        buffer = bytes.withUnsafeBytes { source in
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: source.count, alignment: 16)
            if source.count > 0 { buffer.copyMemory(from: source) }
            return buffer
        }
    }

    /// Takes the bytes of `data` and zeroes `data` itself, so the only copy left is this one.
    /// Use it for a `Data` a framework just handed you (decrypted plaintext, say).
    public convenience init(wiping data: inout Data) {
        self.init(copying: data)
        data.zeroize()
    }

    /// `count` bytes from the system's secure random generator.
    public static func random(count: Int) throws -> SecretBytes {
        let secret = SecretBytes(count: count)
        guard count == 0 || SecRandomCopyBytes(kSecRandomDefault, count, secret.buffer.baseAddress!) == errSecSuccess else {
            throw RandomError.failed
        }
        return secret
    }

    public enum RandomError: Error { case failed }

    deinit {
        wipe()
        buffer.deallocate()
    }

    /// Lends the bytes out for the closure only. Don't let the pointer (or an `Array`/`Data` made
    /// from it) outlive the call.
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(buffer))
    }

    /// Lends a sub-range out, e.g. one half of a seed.
    public func withUnsafeBytes<R>(in range: Range<Int>, _ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        precondition(range.lowerBound >= 0 && range.upperBound <= count)
        return try body(UnsafeRawBufferPointer(rebasing: buffer[range]))
    }

    /// For filling the buffer in place (a C function writing a secret key, say).
    func withUnsafeMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) rethrows -> R {
        try body(buffer)
    }

    /// Zeroes the buffer now; `deinit` does it too.
    func wipe() {
        Self.zero(buffer)
    }

    /// Whether every byte is zero (for tests and sanity checks).
    public var isZero: Bool {
        buffer.allSatisfy { $0 == 0 }
    }

    /// `memset_s` is never optimized away, unlike a plain `memset` on memory about to be freed.
    static func zero(_ bytes: UnsafeMutableRawBufferPointer) {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return }
        _ = memset_s(base, bytes.count, 0, bytes.count)
    }
}

extension Data {
    /// Zeroes this value's bytes in place with `memset_s`. Only reaches the storage this value
    /// owns: if another `Data` (or a slice) shares it, copy-on-write makes a fresh copy and wipes
    /// that instead, so call it on a value nothing else references.
    public mutating func zeroize() {
        withUnsafeMutableBytes { SecretBytes.zero($0) }
    }
}

extension Array where Element == UInt8 {
    /// Zeroes this array's bytes in place with `memset_s` (same caveat as `Data.zeroize()`).
    public mutating func zeroize() {
        withUnsafeMutableBytes { SecretBytes.zero($0) }
    }
}
