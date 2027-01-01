import Darwin
import Foundation

/// The helper's edits to `~/.ssh/authorized_keys`, each under `KeyFileLock`:
///
/// - **append** with `Discovery.authorizeScript`'s semantics: a missing final newline is fixed
///   first, a key whose type and base64 are already on a line is skipped, the file ends `0600`;
/// - **remove** lines *in place*: a copy goes to `authorized_keys.kelpie-backup` (0600) first,
///   then the same inode is truncated and rewritten and `fsync`ed, so its mode, owner and any
///   SELinux label stay. A temp-file rename would make a new inode. Nothing is written when no
///   line matches. Afterwards the file is read again and any line that was meant to stay but is
///   gone (another writer rewrote it without the lock) is put back.
///
/// Every open is `O_NOFOLLOW`, and `~/.ssh` and the file are checked with `lstat` first: not a
/// symlink, owned by the user, not writable by group or others (sshd's StrictModes would ignore
/// the file otherwise).
public struct AuthorizedKeys: Sendable {
    public let paths: PairPaths
    /// Whose files these must be: the user running the helper. Tests set another to see a refusal.
    public let uid: uid_t
    public let lock: KeyFileLock

    /// Test seams: run at the risky moments of a removal, to play another writer.
    struct Seams: Sendable {
        var afterBackup: (@Sendable () -> Void)?
        var afterRewrite: (@Sendable () -> Void)?
    }
    var seams = Seams()

    public init(paths: PairPaths, uid: uid_t = getuid(), lockStaleAfter: TimeInterval = KeyFileLock.staleAfter) {
        self.paths = paths
        self.uid = uid
        self.lock = KeyFileLock(path: paths.lockDir, staleAfter: lockStaleAfter)
    }

    /// The refusal sshd's StrictModes would make silently, said out loud. Creates `~/.ssh`
    /// (0700) if it is missing.
    public func check() throws {
        guard let home = Posix.lstat(paths.home) else { throw PairRefusal("The home directory \(paths.home) doesn't exist") }
        var st = home
        if Posix.isSymlink(home) {
            // A home reached through a symlink is common (/home on some systems); judge where it points.
            guard stat(paths.home, &st) == 0 else { throw PairRefusal("The home directory \(paths.home) doesn't exist") }
        }
        guard Posix.isDirectory(st), st.st_uid == uid || st.st_uid == 0 else {
            throw PairRefusal("\(paths.home) isn't a directory owned by you; sshd would ignore authorized_keys there")
        }
        guard !Posix.isShared(st) else {
            throw PairRefusal("\(paths.home) is writable by group or others, so sshd (StrictModes) would ignore authorized_keys; run chmod go-w \(paths.home)")
        }

        if Posix.lstat(paths.sshDir) == nil {
            guard mkdir(paths.sshDir, 0o700) == 0 || errno == EEXIST else {
                throw PairRefusal(Posix.message("Can't create \(paths.sshDir)"))
            }
        }
        guard let ssh = Posix.lstat(paths.sshDir) else { throw PairRefusal("Can't read \(paths.sshDir)") }
        guard !Posix.isSymlink(ssh) else { throw PairRefusal("~/.ssh is a symlink; add the key by hand") }
        guard Posix.isDirectory(ssh) else { throw PairRefusal("~/.ssh isn't a directory; add the key by hand") }
        guard ssh.st_uid == uid else { throw PairRefusal("~/.ssh isn't owned by you; add the key by hand") }
        guard !Posix.isShared(ssh) else {
            throw PairRefusal("~/.ssh is writable by group or others, so sshd (StrictModes) would ignore it; run chmod 700 ~/.ssh")
        }

        guard let file = Posix.lstat(paths.authorizedKeys) else { return }
        try checkFile(file)
    }

    func checkFile(_ st: stat) throws {
        guard !Posix.isSymlink(st) else { throw PairRefusal("authorized_keys is a symlink; add the key by hand") }
        guard Posix.isRegular(st) else { throw PairRefusal("authorized_keys isn't a regular file; add the key by hand") }
        guard st.st_uid == uid else { throw PairRefusal("authorized_keys isn't owned by you; add the key by hand") }
        guard !Posix.isShared(st) else {
            throw PairRefusal("authorized_keys is writable by group or others, so sshd (StrictModes) would ignore it; run chmod 600 ~/.ssh/authorized_keys")
        }
    }

    /// Opens the file with `O_NOFOLLOW` and checks what was opened (not just what was there a
    /// moment before). nil if it doesn't exist and `create` is false.
    func open(_ flags: Int32, create: Bool) throws -> Int32? {
        let fd = Darwin.open(paths.authorizedKeys, flags | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT : 0), 0o600)
        if fd < 0 {
            if errno == ENOENT && !create { return nil }
            if errno == ELOOP { throw PairRefusal("authorized_keys is a symlink; add the key by hand") }
            throw PairRefusal(Posix.message("Can't open authorized_keys"))
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else { close(fd); throw PairRefusal(Posix.message("Can't read authorized_keys")) }
        do { try checkFile(st) } catch { close(fd); throw error }
        return fd
    }

    // MARK: Appending

    /// Appends the lines whose key isn't there yet, under the lock. Returns the lines added.
    @discardableResult
    public func append(_ lines: [String]) throws -> [String] {
        try check()
        return try lock.withLock { try appendLocked(lines) }
    }

    func appendLocked(_ lines: [String]) throws -> [String] {
        guard let fd = try open(O_RDWR | O_APPEND, create: true) else { return [] }
        defer { close(fd) }
        let content = try Posix.pread(fd)
        var present = Set(Self.lines(of: content).compactMap(Self.key(of:)))
        var exact = Set(Self.lines(of: content))
        var out = Data()
        var added: [String] = []
        for line in lines where !line.isEmpty {
            if let key = Self.key(of: line) {
                guard !present.contains(key) else { continue }
                present.insert(key)
            } else {
                guard !exact.contains(line) else { continue }
            }
            exact.insert(line)
            out.append(Data((line + "\n").utf8))
            added.append(line)
        }
        if !added.isEmpty {
            // A last line without its newline would swallow the first appended key.
            if let last = content.last, last != 0x0A { out.insert(0x0A, at: 0) }
            try Posix.write(fd, out)
        }
        guard fchmod(fd, 0o600) == 0 else { throw PairRefusal(Posix.message("Can't chmod authorized_keys")) }
        fsync(fd)
        return added
    }

    // MARK: Removing

    public struct Removal: Equatable, Sendable {
        /// The lines taken out.
        public var removed: [String] = []
        /// Lines that were meant to stay, went missing after the rewrite, and were put back.
        public var restored: [String] = []
        /// Removed lines found in the file again afterwards (another writer replaced it, by
        /// rename, with a copy made before the removal) and still there after a second pass.
        public var stillPresent: [String] = []
    }

    /// Removes every line `matches` picks, in place, under the lock.
    @discardableResult
    public func remove(where matches: (String) -> Bool) throws -> Removal {
        try check()
        return try lock.withLock { try removeLocked(where: matches) }
    }

    /// Removes the lines byte-equal to `lines` (this run's own lines).
    @discardableResult
    public func remove(exactly lines: [String]) throws -> Removal {
        let set = Set(lines)
        return try remove(where: { set.contains($0) })
    }

    func removeLocked(where matches: (String) -> Bool) throws -> Removal {
        var removal = try removeOnce(where: matches)
        guard !removal.removed.isEmpty else { return removal }
        // A writer that replaced the file by rename after our read put the removed lines back
        // on a new inode, which our rewrite never touched: go again, once, on what is there now.
        let gone = Set(removal.removed)
        guard Self.lines(of: try currentContent()).contains(where: gone.contains) else { return removal }
        let again = try removeOnce(where: matches)
        removal.restored += again.restored
        let now = Set(Self.lines(of: try currentContent()))
        removal.stillPresent = removal.removed.filter(now.contains)
        return removal
    }

    /// The file as it is now, read by path.
    func currentContent() throws -> Data {
        guard let fd = try open(O_RDONLY, create: false) else { return Data() }
        defer { close(fd) }
        return try Posix.pread(fd)
    }

    func removeOnce(where matches: (String) -> Bool) throws -> Removal {
        guard let fd = try open(O_RDWR, create: false) else { return Removal() }
        defer { close(fd) }

        var kept = Data()
        var removal = Removal()
        // Another writer appending without the lock between the read and the truncate would
        // lose its line: read again until nothing was appended in between.
        for attempt in 1...5 {
            let content = try Posix.pread(fd)
            var keep = Data()
            removal.removed = []
            for segment in Self.segments(of: content) {
                let text = String(decoding: segment.last == 0x0A ? segment.dropLast() : segment, as: UTF8.self)
                if matches(text) { removal.removed.append(text) } else { keep.append(segment) }
            }
            guard !removal.removed.isEmpty else { return removal }
            try writeBackup(content)
            seams.afterBackup?()
            let appended = try Posix.pread(fd, from: off_t(content.count))
            if !appended.isEmpty && attempt < 5 { continue }
            kept = keep + appended
            guard ftruncate(fd, 0) == 0 else { throw PairRefusal(Posix.message("Can't rewrite authorized_keys")) }
            try Posix.pwrite(fd, kept, at: 0)
            fsync(fd)
            break
        }
        seams.afterRewrite?()
        removal.restored = try restoreMissing(Self.lines(of: kept))
        return removal
    }

    func writeBackup(_ content: Data) throws {
        let fd = Darwin.open(paths.backup, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PairRefusal(Posix.message("Can't write \(paths.backup)")) }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw PairRefusal(Posix.message("Can't chmod \(paths.backup)")) }
        try Posix.write(fd, content)
        fsync(fd)
    }

    /// Reads the file again (by path: someone may have replaced it) and appends any of `expected`
    /// that is no longer there. Returns the lines put back.
    func restoreMissing(_ expected: [String]) throws -> [String] {
        guard let fd = try open(O_RDWR | O_APPEND, create: true) else { return [] }
        defer { close(fd) }
        let now = try Posix.pread(fd)
        var have: [String: Int] = [:]
        for line in Self.lines(of: now) { have[line, default: 0] += 1 }
        var missing: [String] = []
        for line in expected where !line.isEmpty {
            if let n = have[line], n > 0 { have[line] = n - 1 } else { missing.append(line) }
        }
        guard !missing.isEmpty else { return [] }
        var out = Data(missing.map { $0 + "\n" }.joined().utf8)
        if let last = now.last, last != 0x0A { out.insert(0x0A, at: 0) }
        try Posix.write(fd, out)
        fchmod(fd, 0o600)
        fsync(fd)
        return missing
    }

    // MARK: Parsing

    /// The file's lines, each with its `\n` (the last may have none).
    static func segments(of content: Data) -> [Data] {
        var segments: [Data] = []
        var start = content.startIndex
        for index in content.indices where content[index] == 0x0A {
            segments.append(content[start...index])
            start = content.index(after: index)
        }
        if start < content.endIndex { segments.append(content[start...]) }
        return segments
    }

    static func lines(of content: Data) -> [String] {
        segments(of: content).map { String(decoding: $0.last == 0x0A ? $0.dropLast() : $0, as: UTF8.self) }
    }

    /// The key on a line, `type base64`, wherever it sits among options and comment: the first
    /// field that looks like an SSH key type, with the field after it. nil for a comment line or
    /// a line with no key. This is `authorizeScript`'s rule (a key counts as there whatever the
    /// line's options or comment), matched on whole fields.
    static func key(of line: String) -> String? {
        if line.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("#") { return nil }
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        for (index, field) in fields.enumerated() where index + 1 < fields.count {
            // A type may follow the options with no space before it (`...connect'"ssh-ed25519`).
            let type = String(field.split(separator: "\"", omittingEmptySubsequences: false).last ?? "")
            guard isKeyType(type), isBase64(fields[index + 1]) else { continue }
            return type + " " + fields[index + 1]
        }
        return nil
    }

    static func isKeyType(_ s: String) -> Bool {
        guard s.hasPrefix("ssh-") || s.hasPrefix("ecdsa-") || s.hasPrefix("sk-") else { return false }
        return s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0)
            || ("0"..."9").contains($0) || "@.-".unicodeScalars.contains($0) }
    }

    static func isBase64(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0)
            || ("0"..."9").contains($0) || "+/=".unicodeScalars.contains($0) }
    }
}
