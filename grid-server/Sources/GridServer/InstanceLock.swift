import Foundation
import Darwin

// Disambiguate C function `flock(2)` from `struct flock` in Darwin.
@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Single-instance non-blocking POSIX flock() guard for GridServer.
///
/// Acquires an exclusive non-blocking flock on a lockfile derived from the
/// socket path (so custom `--socket-path` runs and tests never collide with
/// the live server). Writes the current PID while holding the lock and keeps
/// the file descriptor open for the lifetime of the process; the kernel
/// automatically releases the flock on process exit, even on SIGKILL or crash.
final class InstanceLock {

    enum AcquireResult {
        case acquired(InstanceLock)
        case alreadyRunning(holderPID: pid_t?, lockPath: String)
        case failed(errno: Int32, lockPath: String)
    }

    /// Process-lifetime retainer used by GridServer startup so ARC never drops
    /// the lock fd while the server is running.
    static var current: InstanceLock?

    let path: String
    private var fd: Int32

    /// Whether this instance currently holds the open lock file descriptor.
    var isHeld: Bool {
        fd >= 0
    }

    private init(path: String, fd: Int32) {
        self.path = path
        self.fd = fd
    }

    deinit {
        release()
    }

    /// Close the underlying file descriptor, releasing the advisory flock.
    /// Does not unlink the lockfile so concurrent acquirers always lock the
    /// same inode (avoiding the classic flock+unlink race).
    func release() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    /// Derive a deterministic lockfile path for a given Unix socket path.
    /// Normalizes symlinks (e.g. `/tmp` -> `/private/tmp`) and hashes with
    /// deterministic FNV-1a 64-bit so distinct `--socket-path` values never collide.
    static func lockPath(
        forSocketPath socketPath: String,
        stateDir: String = XDG.stateHome + "/thegrid"
    ) -> String {
        let normalized = URL(fileURLWithPath: socketPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        let hashHex = fnv1a64Hex(normalized)
        return (stateDir as NSString).appendingPathComponent("grid-server-\(hashHex).lock")
    }

    /// Acquire the single-instance lock for `socketPath`.
    static func acquire(
        forSocketPath socketPath: String,
        stateDir: String = XDG.stateHome + "/thegrid"
    ) -> AcquireResult {
        let path = lockPath(forSocketPath: socketPath, stateDir: stateDir)
        return acquire(atPath: path)
    }

    /// Acquire an exclusive non-blocking flock at an explicit lockfile path.
    static func acquire(atPath path: String) -> AcquireResult {
        let dir = (path as NSString).deletingLastPathComponent
        if !dir.isEmpty {
            try? FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true
            )
        }

        // Open without O_TRUNC so a second instance does not clobber the
        // holder's PID before flock() rejects it. O_CLOEXEC prevents child
        // processes (pkill, tmux, zoxide, shell, etc.) from inheriting the fd
        // and keeping the lock held if grid-server exits.
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            return .failed(errno: errno, lockPath: path)
        }

        if posixFlock(fd, LOCK_EX | LOCK_NB) == 0 {
            writePID(getpid(), to: fd)
            return .acquired(InstanceLock(path: path, fd: fd))
        }

        let err = errno
        if err == EWOULDBLOCK || err == EAGAIN {
            let holderPID = readPID(from: fd)
            Darwin.close(fd)
            return .alreadyRunning(holderPID: holderPID, lockPath: path)
        }

        Darwin.close(fd)
        return .failed(errno: err, lockPath: path)
    }

    // MARK: - Helpers

    private static func writePID(_ pid: pid_t, to fd: Int32) {
        _ = Darwin.ftruncate(fd, 0)
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        let bytes = Array("\(pid)\n".utf8)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = Darwin.write(fd, base, raw.count)
        }
    }

    private static func readPID(from fd: Int32) -> pid_t? {
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        var buf = [UInt8](repeating: 0, count: 64)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0 else { return nil }
        let str = String(decoding: buf[0..<n], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = pid_t(str), pid > 0 else { return nil }
        return pid
    }

    /// Deterministic 64-bit FNV-1a hash (unlike Swift's Hasher, which is
    /// randomly seeded per process).
    private static func fnv1a64Hex(_ input: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}
