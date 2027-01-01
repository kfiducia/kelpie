import CryptoKit
import Foundation
import HerdrKit
import LocalAuthentication
import Security

/// The phone's SSH key, sealed by a post-quantum Secure Enclave key.
///
/// - The SSH key is made on the phone and stored only encrypted (AES-256-GCM).
/// - The AES key comes from an ML-KEM-1024 key inside the Secure Enclave that
///   needs Face ID (`.biometryCurrentSet`): the enclave decapsulates a stored
///   ciphertext, and HKDF-SHA256 turns the secret into the AES key. So the
///   stored blob is useless off this phone or without your face, and
///   re-enrolling a face makes it unusable (make a new key and authorize it again).
/// - While signing, the P-384 key is in this app's memory; only the Secure
///   Enclave part never leaves the chip.
/// Every visit asks Face ID afresh: an unlock this app didn't ask for never opens the key.
enum KeyStore {
    private static let service = "com.kfiducia.kelpie.ssh"
    /// The Secure Enclave ML-KEM-1024 key (its wrapped form).
    private static let wrapAccount = "wrap-mlkem1024-b"
    /// The encrypted SSH key: ML-KEM-1024 ciphertext + AES-GCM sealed box.
    private static let sealedAccount = "ssh-key-b"
    private static let publicAccount = "ssh-key-b.pub"
    private static let info = Data("herdr-ssh-key-v2 mlkem1024".utf8)
    private static let ciphertextLength = 1568 // ML-KEM-1024

    enum KeyError: LocalizedError {
        case noSecureEnclave
        case keychain(OSStatus)
        case accessControl
        case corrupt

        var errorDescription: String? {
            switch self {
            case .noSecureEnclave: "This device has no Secure Enclave, so Kelpie can't protect its key."
            case .keychain(let status): "Keychain error \(status)."
            case .accessControl: "Couldn't set up Face ID protection for the key."
            case .corrupt: "The stored key can't be read. Make a new one under Machines → This phone's key."
            }
        }
    }

    /// The phone's `authorized_keys` lines, saved when the keys were made (opening the sealed
    /// keys to read them would ask for Face ID): the post-quantum ML-DSA-44+Ed25519 key first,
    /// then the P-384 key for servers older than OpenSSH 10.5.
    static var publicKeyLine: String? {
        read(publicAccount).flatMap { String(data: $0, encoding: .utf8) }
    }

    // The sealed payload: P-384 raw key (48 bytes), then the ML-DSA-44+Ed25519 seed (64 bytes);
    // keys made before the ML-DSA key existed hold only the 48 P-384 bytes and the next unlock
    // adds it. Packing and unpacking live in HerdrKit's SSHKeyPayload (unit-tested there).

    private static func publicLines(p384: P384.Signing.PrivateKey, mldsa: MLDSA44Ed25519Key?) -> String {
        let comment = "kelpie-\(UIDeviceName.current)"
        var lines: [String] = []
        if let mldsa { lines.append(SSHTransport.authorizedKeyLine(for: NIOSSHPrivateKey(custom: mldsa), comment: comment)) }
        lines.append(SSHTransport.authorizedKeyLine(for: NIOSSHPrivateKey(p384Key: p384), comment: comment))
        return lines.joined(separator: "\n")
    }

    /// Seals `payload` to the Secure Enclave key: encapsulating needs no Face ID.
    private static func seal(_ payload: SecretBytes, to wrapper: SecureEnclave.MLKEM1024.PrivateKey) throws -> Data {
        let encapsulation = try wrapper.publicKey.encapsulate()
        let key = symmetricKey(encapsulation.sharedSecret, encapsulation.encapsulated)
        let sealed = try payload.withUnsafeBytes { try AES.GCM.seal($0, using: key) }
        guard let box = sealed.combined, encapsulation.encapsulated.count == ciphertextLength else { throw KeyError.corrupt }
        return encapsulation.encapsulated + box
    }

    /// Makes the keys if there are none yet. No Face ID needed to create them.
    static func ensureKey() throws {
        // Earlier keys: Secure Enclave P-256, then P-384 sealed by a P-256 wrapper. No P-256 stays on the phone.
        for legacy in ["ssh-key-a", "ssh-key-a.pub", "wrap-p256-a", "ssh-p384-a", "ssh-p384-a.pub"] where read(legacy) != nil {
            Diagnostics.note("ensureKey: deleting superseded key item \(legacy)")
            delete(legacy)
        }
        // Only make keys when the Keychain says plainly that there are none. Any other answer
        // (the phone locked, a Keychain error) must never lead to overwriting the real keys.
        let sealed = lookup(sealedAccount), wrap = lookup(wrapAccount)
        for status in [sealed.status, wrap.status] where status != errSecSuccess && status != errSecItemNotFound {
            throw KeyError.keychain(status)
        }
        switch (sealed.data, wrap.data) {
        case (.some, .some):
            return
        case (nil, nil):
            break
        default:
            // Half a key: don't guess. The person can make a new key from the app.
            throw KeyError.corrupt
        }
        try makeKeys()
    }

    /// Deletes this phone's keys and makes new ones. Machines that had the old keys
    /// authorized must be given the new lines. For after a Face ID change, which makes the old
    /// keys unusable for good.
    static func reset() throws {
        for account in [sealedAccount, wrapAccount, publicAccount] { delete(account) }
        Diagnostics.note("keys: reset by the person")
        try makeKeys()
    }

    private static func makeKeys() throws {
        Diagnostics.note("ensureKey: making a new key sealed by a Secure Enclave ML-KEM-1024 key")
        guard SecureEnclave.isAvailable else { throw KeyError.noSecureEnclave }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], &error
        ) else { throw KeyError.accessControl }
        let wrapper = try SecureEnclave.MLKEM1024.PrivateKey(accessControl: access)

        let p384 = P384.Signing.PrivateKey()
        let mldsa = try MLDSA44Ed25519Key()
        let lines = publicLines(p384: p384, mldsa: mldsa)
        try write(Data(lines.utf8), account: publicAccount)
        try write(seal(SSHKeyPayload.pack(p384: p384, mldsa: mldsa), to: wrapper), account: sealedAccount)
        try write(wrapper.dataRepresentation, account: wrapAccount)
        writePublicKeyFile(lines)
    }

    /// Asks for Face ID, then returns the SSH keys ready to sign, the post-quantum one first.
    ///
    /// Face ID agreeing and the enclave agreeing are two different questions. `LAContext` will
    /// answer for an unlock this app didn't cause — a passcode a minute ago, or a session still
    /// coming up as a widget link or the Live Activity resumes — and the enclave won't. So a key
    /// that won't open the first time is opened again, right after a Face ID prompt of its own,
    /// and only the second refusal is called `lost`. That word is worth a prompt: it tells the
    /// person to delete their only login key and re-authorize every machine, and
    /// `docs/notes/phone-key-unlock.md` is the phone log where three passing refusals said
    /// exactly that.
    ///
    /// `frontmost` is asked before the second prompt: right after the first sheet closes the app
    /// can still be coming forward, and a prompt iOS refuses then would measure nothing. If the app
    /// isn't in front, or iOS dismisses the second prompt, the first refusal is what's reported
    /// (passing, so the badge offers to try again) rather than a cancel that hides it.
    static func unlockedKeys(reason: String, frontmost: @MainActor () async -> Bool) async throws -> [NIOSSHPrivateKey] {
        let opened = try await KeyOpenRetry.run(
            open: { first in try await open(reason: reason, after: first) },
            frontmost: frontmost,
            note: { Diagnostics.note($0) }
        )
        let p384 = opened.p384
        let mldsa: MLDSA44Ed25519Key
        if let stored = opened.mldsa {
            mldsa = stored
        } else {
            // Made before the post-quantum key: add it, keeping the P-384 key that's already authorized.
            do {
                mldsa = try MLDSA44Ed25519Key()
                let lines = publicLines(p384: p384, mldsa: mldsa)
                try write(seal(SSHKeyPayload.pack(p384: p384, mldsa: mldsa), to: opened.wrapper), account: sealedAccount)
                try write(Data(lines.utf8), account: publicAccount)
                writePublicKeyFile(lines)
            } catch {
                // The key opened fine; only adding the newer key failed. Connect with what there is.
                Diagnostics.note("keys: couldn't add the ML-DSA-44+Ed25519 key: \(error)")
                return [NIOSSHPrivateKey(p384Key: p384)]
            }
            Diagnostics.note("keys: added the ML-DSA-44+Ed25519 key")
        }
        return [NIOSSHPrivateKey(custom: mldsa), NIOSSHPrivateKey(p384Key: p384)]
    }

    /// What one Face ID buys: the opened keys, and the wrapper that opened them (needed to seal
    /// the newer key onto the same pair without asking for Face ID a third time).
    private typealias Opened = (p384: P384.Signing.PrivateKey, mldsa: MLDSA44Ed25519Key?,
                                 wrapper: SecureEnclave.MLKEM1024.PrivateKey)

    /// Face ID, then the enclave, then the AEAD open, each step labelled where it refused.
    ///
    /// `first`, the first try's refusal (nil on the first try), decides the meaning of an enclave
    /// refusal rather than which line threw, because both of the passing causes look the same
    /// from here: an enclave that won't honour this session and an enclave whose key was orphaned
    /// by a change to Face ID can come back with the same code and neither carries a reason.
    /// Asking again is the only cheap test of the difference, and it's the one that has to be
    /// taken before a permanent claim is made off a temporary answer (`KeyOpenFailure.enclaveRefused`).
    private static func open(reason: String, after first: KeyOpenFailure?) async throws -> Opened {
        let context = LAContext()
        // Face ID's own errors (cancel, a miss, lockout) pass through as LAErrors. No reuse of an
        // unlock the app didn't ask for: `LAContext` would accept one, and the enclave would
        // refuse it a line later and be reported as a lost key.
        try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
        // Past here every failure is labelled where it happens: gone for good, or passing.
        let wrap = lookup(wrapAccount), sealedItem = lookup(sealedAccount)
        for item in [wrap, sealedItem] where item.data == nil {
            throw KeyOpenFailure(lost: item.status == errSecItemNotFound, detail: "Keychain \(item.status)")
        }
        guard let wrapBlob = wrap.data, let sealed = sealedItem.data else { throw KeyOpenFailure(lost: true, detail: "missing") }
        guard sealed.count > ciphertextLength else {
            throw KeyOpenFailure(lost: true, detail: "the stored key is \(sealed.count) bytes, not a sealed pair")
        }
        let ciphertext = Data(sealed.prefix(ciphertextLength))
        var opened: Data
        let wrapper: SecureEnclave.MLKEM1024.PrivateKey
        let secret: SymmetricKey
        do {
            wrapper = try SecureEnclave.MLKEM1024.PrivateKey(dataRepresentation: wrapBlob, authenticationContext: context)
            secret = try wrapper.decapsulate(ciphertext)
        } catch {
            // Face ID said yes a moment ago and the enclave still won't open the key. Usually the
            // session rather than the key: only the same refusal twice is a loss.
            throw KeyOpenFailure.enclaveRefused(error, after: first)
        }
        do {
            opened = try AES.GCM.open(.init(combined: sealed.dropFirst(ciphertextLength)), using: symmetricKey(secret, ciphertext))
        } catch {
            // The wrapper opened, so this isn't a session answer: the stored key no longer matches
            // it. Only a new key fixes that, and a change to Face ID is the usual way it happens.
            throw KeyOpenFailure(lost: true, detail: "the stored key no longer matches its wrapper: \(KeyOpenFailure.detail(error))")
        }
        // Move the plaintext keys into a buffer that's zeroed on free, and zero CryptoKit's Data.
        let unpacked: (p384: P384.Signing.PrivateKey, mldsa: MLDSA44Ed25519Key?)
        do {
            unpacked = try SSHKeyPayload.unpack(SecretBytes(wiping: &opened))
        } catch SSHKeyPayload.PayloadError.badLength {
            throw KeyOpenFailure(lost: true, detail: "the opened key is unreadable")
        }
        return (unpacked.p384, unpacked.mldsa, wrapper)
    }

    private static func symmetricKey(_ secret: SymmetricKey, _ ciphertext: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: ciphertext, info: info, outputByteCount: 32)
    }

    /// Documents/kelpie-phone.pub, so the key can be fetched from the Mac
    /// (devicectl) or shared from the Files app. It's public; nothing secret.
    static func writePublicKeyFile(_ line: String? = publicKeyLine) {
        guard let line, let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try? (line + "\n").write(to: docs.appendingPathComponent("kelpie-phone.pub"), atomically: true, encoding: .utf8)
    }

    // MARK: - Keychain

    private static func read(_ account: String) -> Data? {
        lookup(account).data
    }

    /// The item and the Keychain's answer: `errSecItemNotFound` is the only "there is none".
    private static func lookup(_ account: String) -> (data: Data?, status: OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        return (status == errSecSuccess ? out as? Data : nil, status)
    }

    /// Replaces the item in place, so a failure never leaves the old value deleted.
    private static func write(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeyError.keychain(update) }
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeyError.keychain(status) }
    }

    private static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// A short, key-comment-safe name for this phone.
enum UIDeviceName {
    static var current: String {
        let raw = ProcessInfo.processInfo.hostName.components(separatedBy: ".").first ?? "iphone"
        return raw.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }
    }
}
