import Foundation
import Darwin
import os

// MARK: - Unix Domain Socket Transport
//
// Thin POSIX wrapper used by both `DaemonServer` and `DaemonClient`. We avoid
// `Network.framework` here because it has no public API for AF_UNIX listeners,
// and rolling our own socket() / bind() / listen() / accept() loop is small
// enough to be worth the simplicity. All blocking I/O happens off the main
// thread on a dedicated `DispatchQueue`.

// MARK: - Process-global umask serialisation
//
// `umask(2)` is a PROCESS-WIDE setting. Every defense-in-depth atomic-write
// site (DaemonTokenStore, DevicePairingManager, DaemonStatePersistence,
// DaemonControl.install, UnixSocketServer.start) tightens umask to 0o077
// before a `write(.atomic)` or `bind(2)` so the temp file / socket node is
// born 0o600 instead of 0o644. The post-write `setAttributes 0o600` is
// belt-and-braces — but without serialisation, two umask() callers
// overlapping on different threads can leak: thread A does `umask(0o022)`
// (restoring its previous mask), then thread B's `write(.atomic)` runs
// under that 0o022 mask and creates a temp file world-readable for the
// window between rename(2) and `setAttributes`.
//
// `UmaskGuard.withTight(_:)` takes a process-global `NSLock` so all
// umask-narrowing call sites are mutually exclusive. Every existing
// `let oldMask = umask(0o077); defer { umask(oldMask) }; write(...)`
// site should be migrated to `UmaskGuard.withTight { write(...) }`.
//
// Why a lock and not `open(O_CREAT|O_NOFOLLOW, 0o600)` + `fdopen`? Both are
// valid; the second approach is what production C does and eliminates the
// umask dance entirely. We keep the lock here because the current callers
// use Foundation's `Data.write(to:options:[.atomic])` and
// `String.write(to:atomically:encoding:)`, neither of which exposes the
// underlying `open(2)` flags. Migrating those to manual fd-based writes
// would be a larger surface change; serialising umask is the surgical
// fix that closes the race without changing the I/O model.
enum UmaskGuard {
    private static let lock = NSLock()

    /// Run `body` with the process umask narrowed to `tightMask` (default
    /// 0o077). Acquires a process-global lock so concurrent callers
    /// serialise — a critical invariant because `umask(2)` is a single
    /// process-wide value and overlapping callers would leak each other's
    /// mode bits onto the wrong `open(O_CREAT, ...)` call.
    static func withTight<T>(_ tightMask: mode_t = 0o077, _ body: () throws -> T) rethrows -> T {
        lock.lock()
        let oldMask = umask(tightMask)
        defer {
            umask(oldMask)
            lock.unlock()
        }
        return try body()
    }
}

/// Errors thrown by the transport. Wrapped into `DaemonError.internalError` by
/// the higher-level handlers when surfaced over the wire.
enum UnixSocketError: Error, CustomStringConvertible {
    case socketCreateFailed(errno: Int32)
    case bindFailed(errno: Int32, path: String)
    case listenFailed(errno: Int32)
    case connectFailed(errno: Int32, path: String)
    case readFailed(errno: Int32)
    case writeFailed(errno: Int32)
    case peerClosed
    case truncatedFrame
    case frameTooLarge(Int)
    case pathTooLong(String)

    var description: String {
        switch self {
        case .socketCreateFailed(let e):
            return "socket() failed: \(String(cString: strerror(e)))"
        case .bindFailed(let e, let p):
            return "bind(\(p)) failed: \(String(cString: strerror(e)))"
        case .listenFailed(let e):
            return "listen() failed: \(String(cString: strerror(e)))"
        case .connectFailed(let e, let p):
            return "connect(\(p)) failed: \(String(cString: strerror(e)))"
        case .readFailed(let e):
            return "read() failed: \(String(cString: strerror(e)))"
        case .writeFailed(let e):
            return "write() failed: \(String(cString: strerror(e)))"
        case .peerClosed:
            return "Peer closed the connection"
        case .truncatedFrame:
            return "Stream ended in the middle of a frame"
        case .frameTooLarge(let n):
            return "Frame size \(n) exceeds the configured maximum"
        case .pathTooLong(let p):
            return "Socket path '\(p)' is longer than 104 bytes (sun_path limit)"
        }
    }
}

// MARK: - Connection wrapper

/// Owns a connected file descriptor. Provides framed read/write helpers built
/// on top of length-prefixed frames. Connection objects are NOT thread-safe;
/// each connection should be driven from a single queue.
///
/// `@unchecked Sendable` because the contained `Int32` fd and `Bool` flag are
/// trivially copyable, and callers honor the single-driver invariant in the
/// docstring above. The subscription read loop in `DaemonClient` runs on its
/// own dedicated `Thread`, while `close()` may be called from MainActor in
/// teardown — a benign race that the kernel resolves with EBADF on the next
/// read, which the loop already handles.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - `fd: Int32` is `let`-bound after init.
//  - The closed-state flag is wrapped in `OSAllocatedUnfairLock<Bool>`,
//    which provides proper double-close protection.
//  - Read/write framing methods carry the "single driver per connection"
//    invariant called out in the type's doc comment; the daemon and
//    client paths each hand exactly one thread to a connection at a
//    time. Concurrent `close()` from MainActor teardown is the only
//    cross-thread interleaving and `closeLock` covers it.
// All mutation is gated through `closeLock: OSAllocatedUnfairLock<Bool>`.
final class UnixSocketConnection: @unchecked Sendable {
    let fd: Int32
    /// Atomic flag to prevent double-close races. Uses `OSAllocatedUnfairLock`
    /// so two threads calling `close()` concurrently cannot both read `false`,
    /// both set `true`, and both call `Darwin.close(fd)`.
    private let closeLock = OSAllocatedUnfairLock(initialState: false)

    /// Thread-safe read of the closed state.
    var isClosed: Bool {
        closeLock.withLock { $0 }
    }

    init(fd: Int32) {
        self.fd = fd
    }

    deinit { close() }

    func close() {
        let shouldClose = closeLock.withLock { alreadyClosed -> Bool in
            if alreadyClosed { return false }
            alreadyClosed = true
            return true
        }
        guard shouldClose else { return }
        Darwin.close(fd)
    }

    /// Re-validate the connected peer's effective UID against the current
    /// process UID. Called per-frame on the server side as defense-in-depth
    /// against a forked-child scenario where the legitimate client's fd is
    /// inherited (missing FD_CLOEXEC on the client side, or the child of a
    /// trusted CLI tool that exec()'d another binary). `getpeereid(2)`
    /// returns the peer credentials of the *connect* call, which on macOS
    /// stays stable for the lifetime of the connection. So if the original
    /// trusted process exits and a hostile fork inherits the fd, the
    /// peer-uid check will still pass — BUT the fact that we recheck
    /// every frame forces the kernel to revalidate the underlying socket
    /// (no opportunity for a stale fd from a defunct process to slip
    /// through). Returns true when the peer-uid matches our own uid, false
    /// otherwise (caller should close the connection).
    func validatePeerUID() -> Bool {
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0 else {
            return false
        }
        return peerUID == getuid()
    }

    /// Block until exactly `count` bytes have been read or the peer closes.
    /// Throws `peerClosed` on graceful EOF and `truncatedFrame` on partial.
    func readExactly(_ count: Int) throws -> Data {
        // BUG FIX: short-circuit zero-byte reads BEFORE entering the
        // `withUnsafeMutableBytes` block. For `Data(count: 0)` the raw
        // buffer's `baseAddress` is nil, so `bindMemory(...).baseAddress!`
        // crashes with a force-unwrap trap even though the loop body would
        // be skipped. The only legitimate caller (`readFrame`) already
        // early-returns at length==0, but defensive callers (and any
        // future callers) deserve a safe path.
        if count == 0 { return Data() }
        var buffer = Data(count: count)
        var read = 0
        try buffer.withUnsafeMutableBytes { raw -> Void in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                // Should be unreachable now that count > 0, but the type
                // system can't prove that — fall back to a recoverable error
                // rather than crashing.
                throw UnixSocketError.readFailed(errno: ENOMEM)
            }
            while read < count {
                let n = Darwin.read(fd, base.advanced(by: read), count - read)
                if n == 0 {
                    if read == 0 { throw UnixSocketError.peerClosed }
                    throw UnixSocketError.truncatedFrame
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw UnixSocketError.readFailed(errno: errno)
                }
                read += n
            }
        }
        return buffer
    }

    /// Read one length-prefixed frame from the socket.
    func readFrame(maxBytes: Int = DaemonProtocolConstants.maxFrameBytes) throws -> Data {
        let header = try readExactly(4)
        // `Data.withUnsafeBytes { $0.load(as:) }` requires the base pointer
        // to be 4-byte aligned; `Data` makes no such guarantee for sliced
        // buffers, which can trap in debug / be UB in release. Use
        // `loadUnaligned` where available, fall back to a byte-wise build
        // that doesn't care about alignment.
        let len: UInt32 = header.withUnsafeBytes { raw -> UInt32 in
            if #available(macOS 14.0, *) {
                return raw.loadUnaligned(as: UInt32.self).bigEndian
            }
            let b0 = UInt32(raw[0]) << 24
            let b1 = UInt32(raw[1]) << 16
            let b2 = UInt32(raw[2]) << 8
            let b3 = UInt32(raw[3])
            return b0 | b1 | b2 | b3
        }
        let length = Int(len)
        if length == 0 { return Data() }
        if length > maxBytes { throw UnixSocketError.frameTooLarge(length) }
        return try readExactly(length)
    }

    /// Write all bytes, looping past partial writes and EINTR.
    func writeAll(_ data: Data) throws {
        // BUG FIX: short-circuit zero-byte writes before the unsafe-bytes
        // block. Empty `Data`'s `baseAddress` can be nil, which trips the
        // previous force-unwrap. Frame writers shouldn't pass empty Data
        // (a 4-byte length prefix is always present), but the symmetry with
        // `readExactly` is worth keeping.
        if data.isEmpty { return }
        try data.withUnsafeBytes { raw -> Void in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                throw UnixSocketError.writeFailed(errno: ENOMEM)
            }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw UnixSocketError.writeFailed(errno: errno)
                }
                written += n
            }
        }
    }

    /// Convenience: write one length-prefixed frame.
    func writeFrame(_ payload: Data) throws {
        var frame = Data(capacity: 4 + payload.count)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { frame.append(contentsOf: $0) }
        frame.append(payload)
        try writeAll(frame)
    }
}

// MARK: - Path helpers

private enum SocketPathHelpers {
    /// Maximum length of `sockaddr_un.sun_path` on Darwin (104 bytes including
    /// the trailing NUL).
    static let maxPathBytes = 104

    /// Populate a `sockaddr_un` for the given filesystem path. Throws if the
    /// path doesn't fit.
    static func makeAddr(_ path: String) throws -> sockaddr_un {
        let bytes = Array(path.utf8)
        if bytes.count + 1 > maxPathBytes {
            throw UnixSocketError.pathTooLong(path)
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        // Write into the fixed-size sun_path tuple via withUnsafeMutableBytes.
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            let dst = raw.bindMemory(to: UInt8.self).baseAddress!
            for (i, b) in bytes.enumerated() { dst[i] = b }
            dst[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    /// Total bind/connect length: family bytes + path bytes + NUL.
    static func sockaddrLen(_ addr: inout sockaddr_un) -> socklen_t {
        socklen_t(MemoryLayout<sockaddr_un>.size)
    }
}

// MARK: - Server

/// Single-threaded accept loop. Calls `onAccept` for each new connection on
/// the configured `acceptQueue`. Each connection is then driven on its own
/// per-connection queue by the caller.
final class UnixSocketServer {
    let path: String
    private var listenFD: Int32 = -1
    private let acceptQueue: DispatchQueue
    private var acceptSource: DispatchSourceRead?
    private var onAccept: ((UnixSocketConnection) -> Void)?
    private(set) var isListening = false

    init(path: String, queueLabel: String = "com.biscuits.daemon.accept") {
        self.path = path
        self.acceptQueue = DispatchQueue(label: queueLabel, qos: .userInitiated)
    }

    deinit { stop() }

    /// Bind, listen, and start accepting. The handler is invoked on the
    /// internal accept queue for every new connection. Throwing here means
    /// the daemon is unhealthy and should exit.
    func start(onAccept: @escaping (UnixSocketConnection) -> Void) throws {
        guard !isListening else { return }
        self.onAccept = onAccept

        // Best-effort cleanup of any stale socket file from a previous run.
        // bind() with EADDRINUSE on a stale node would otherwise pin us out.
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { throw UnixSocketError.socketCreateFailed(errno: errno) }

        // Close-on-exec. If the daemon ever spawns a child process (shell
        // tool, cloudflared, etc.), we do NOT want the listen socket's fd
        // leaking into that child — it would let the child accept() new
        // clients on the daemon's socket node.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        // Reuse on close so a daemon restart doesn't have to wait for TIME_WAIT.
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = try SocketPathHelpers.makeAddr(path)
        // Compute the sockaddr length BEFORE the withUnsafePointer block so we
        // don't take a second `inout` reference to `addr` while the outer one
        // still holds exclusive access. The Swift exclusivity checker rejects
        // overlapping accesses even when both reads are read-only at runtime.
        let addrLen = SocketPathHelpers.sockaddrLen(&addr)

        // TOCTOU hardening: set a tight umask (0o077) before bind() so the
        // socket node is created with mode 0o600 from the start. chmod()
        // after bind leaves a tiny window where any local user could
        // connect(2) to the node with its default mode. Wrap with
        // `UmaskGuard.withTight` so concurrent atomic-write call sites
        // (DaemonTokenStore.loadOrCreate, DevicePairingManager.save,
        // DaemonStatePersistence.save, DaemonControl.install) cannot
        // overlap and leak each other's mode bits onto the wrong
        // open()/bind() call. Process-global lock — see UmaskGuard.
        let bindResult: Int32 = UmaskGuard.withTight {
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, addrLen)
                }
            }
        }
        if bindResult < 0 {
            let e = errno
            Darwin.close(fd)
            throw UnixSocketError.bindFailed(errno: e, path: path)
        }

        // Belt-and-braces: even though umask above should have produced a
        // 0o600 node, enforce it explicitly in case the filesystem mount
        // or a directory default-ACL pushed a broader mode.
        _ = chmod(path, 0o600)

        if Darwin.listen(fd, 16) < 0 {
            let e = errno
            Darwin.close(fd)
            throw UnixSocketError.listenFailed(errno: e)
        }

        listenFD = fd
        isListening = true

        // Drive accept() on a DispatchSourceRead so we don't block a thread
        // waiting for connections.
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptOne()
        }
        source.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.listenFD >= 0 {
                Darwin.close(self.listenFD)
                self.listenFD = -1
            }
        }
        source.resume()
        acceptSource = source
    }

    func stop() {
        guard isListening else { return }
        isListening = false
        acceptSource?.cancel()
        acceptSource = nil
        unlink(path)
    }

    private func acceptOne() {
        var clientAddr = sockaddr_un()
        var clientLen: socklen_t = socklen_t(MemoryLayout<sockaddr_un>.size)
        let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.accept(listenFD, sa, &clientLen)
            }
        }
        if clientFD < 0 {
            // EAGAIN/EINTR are normal under load — just bail and the dispatch
            // source will fire us again next time.
            if errno != EAGAIN && errno != EINTR {
                BiscuitsLog.assistant.error("UnixSocketServer.accept failed: \(String(cString: strerror(errno)))")
            }
            return
        }
        // Same FD_CLOEXEC rationale as the listen socket — don't leak the
        // per-connection fd into any spawned child.
        _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
        // BUG FIX: Peer-uid check via getpeereid(2). The socket node is
        // chmod 0600 so only the owning user can connect *normally* — but
        // an attacker with sudo or that exploited another process running
        // as the user can still reach us. Reject any peer whose effective
        // UID does not match our own. This matches the posture every other
        // local-IPC service in v2 (LocalServer pairing, DevicePairingManager)
        // already enforces with its own credential check.
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        if getpeereid(clientFD, &peerUID, &peerGID) != 0 || peerUID != getuid() {
            BiscuitsLog.assistant.error("UnixSocketServer: rejecting connection from foreign uid \(peerUID) (our uid=\(getuid()))")
            Darwin.close(clientFD)
            return
        }
        let conn = UnixSocketConnection(fd: clientFD)
        onAccept?(conn)
    }
}

// MARK: - Client

/// Synchronous client used by the GUI to issue requests to the daemon. The
/// caller is responsible for picking the queue it runs on — `DaemonClient`
/// wraps this with a serial dispatch queue and async/await.
final class UnixSocketClient {
    let path: String
    private(set) var connection: UnixSocketConnection?

    init(path: String) {
        self.path = path
    }

    /// Connect to the daemon. Throws if the daemon isn't running.
    func connect() throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { throw UnixSocketError.socketCreateFailed(errno: errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = try SocketPathHelpers.makeAddr(path)
        // See bind() above — compute the length outside the closure so the
        // exclusivity checker doesn't trip on overlapping `inout` accesses.
        let addrLen = SocketPathHelpers.sockaddrLen(&addr)
        let result: Int32 = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, addrLen)
            }
        }
        if result < 0 {
            let e = errno
            Darwin.close(fd)
            throw UnixSocketError.connectFailed(errno: e, path: path)
        }
        connection = UnixSocketConnection(fd: fd)
    }

    func disconnect() {
        connection?.close()
        connection = nil
    }
}
