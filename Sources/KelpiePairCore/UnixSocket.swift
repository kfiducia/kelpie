import Darwin
import Foundation

/// The pairing's Unix socket, `~/.local/state/kelpie/pair/<id>.sock`, in a 0700 directory.
enum UnixSocket {
    static var maxPathBytes: Int { MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1 }

    /// Creates the socket directory (each missing part 0700) and checks the last part: a real
    /// directory, owned by `uid`, mode 0700.
    static func prepareDirectory(_ paths: PairPaths, uid: uid_t) throws {
        var path = paths.home
        for part in [".local", "state", "kelpie", "pair"] {
            path += "/" + part
            guard mkdir(path, 0o700) == 0 || errno == EEXIST else {
                throw PairRefusal(Posix.message("Can't create \(path)"))
            }
        }
        let fd = open(paths.socketDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PairRefusal("\(paths.socketDir) isn't a directory (or is a symlink)") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == uid else { throw PairRefusal("\(paths.socketDir) isn't owned by you") }
        guard fchmod(fd, 0o700) == 0 else { throw PairRefusal(Posix.message("Can't chmod \(paths.socketDir)")) }
    }

    static func address(_ path: String) throws -> sockaddr_un {
        guard path.utf8.count <= maxPathBytes else {
            throw PairRefusal("The socket path \(path) is \(path.utf8.count) bytes; Unix sockets allow \(maxPathBytes). Use a home directory with a shorter path")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
        }
        return addr
    }

    static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PairRefusal(Posix.message("Can't make a socket")) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        noSigPipe(fd)
        return fd
    }

    static func noSigPipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func listen(at path: String) throws -> Int32 {
        var addr = try address(path)
        let fd = try makeSocket()
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else {
            let message = Posix.message("Can't create the socket \(path)")
            close(fd)
            throw PairRefusal(message)
        }
        chmod(path, 0o600)
        guard Darwin.listen(fd, 8) == 0 else {
            let message = Posix.message("Can't listen on \(path)")
            close(fd)
            unlink(path)
            throw PairRefusal(message)
        }
        return fd
    }

    /// nil when nobody is listening.
    static func connect(to path: String) throws -> Int32? {
        var addr = try address(path)
        let fd = try makeSocket()
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Waits up to `milliseconds` for a connection.
    static func accept(_ listener: Int32, milliseconds: Int32) -> Int32? {
        guard Posix.waitReadable(listener, milliseconds: milliseconds) else { return nil }
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        noSigPipe(fd)
        return fd
    }

    /// The uid of the process at the other end.
    static func peerUID(_ fd: Int32) -> uid_t? {
        var uid = uid_t(), gid = gid_t()
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }
}
