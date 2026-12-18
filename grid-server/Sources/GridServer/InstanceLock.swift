import Foundation
import Darwin

/// Single-instance non-blocking POSIX flock() guard for GridServer.
///
/// Acquires an exclusive non-blocking flock on a lockfile derived directly from
/// the canonicalized socket parent directory and socket basename (e.g.
/// `<realpath(dirname(socketPath))>/<basename(socketPath)>.lock`), so two
/// processes targeting the same socket always lock the same file regardless of
/// `XDG_STATE_HOME` or whether the socket file currently exists, while custom
/// `--socket-path` runs and tests never collide with the live server. Writes
/// the current PID while holding the lock and keeps the file descriptor open
/// for the lifetime of the process; the kernel automatically releases the flock
/// on process exit, even on SIGKILL or crash.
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

    /// Derive a deterministic lockfile path directly from the canonicalized
    /// parent directory and socket basename:
    /// `<realpath(dirname(socketPath))>/<basename(socketPath)>.lock`.
    /// Never resolves symlinks on the socket entry itself and does not depend
    /// on `XDG_STATE_HOME`, so two processes targeting the same socket always
    /// hit the exact same lockfile regardless of environment or socket existence.
    static func lockPath(forSocketPath socketPath: String) -> String {
        let standardized = URL(fileURLWithPath: socketPath).standardizedFileURL
        let parentDir = canonicalizeDirectory(standardized.deletingLastPathComponent().path)
        let basename = standardized.lastPathComponent
        return (parentDir as NSString).appendingPathComponent("\(basename).lock")
    }

    /// Acquire the single-instance lock for `socketPath`.
    static func acquire(forSocketPath socketPath: String) -> AcquireResult {
        let path = lockPath(forSocketPath: socketPath)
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

        var flockResult: Int32
        repeat {
            flockResult = flock(fd, LOCK_EX | LOCK_NB)
        } while flockResult == -1 && errno == EINTR

        if flockResult == 0 {
            if let writeErr = writePID(getpid(), to: fd) {
                Darwin.close(fd)
                return .failed(errno: writeErr, lockPath: path)
            }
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

    /// Canonicalize a directory path with `realpath(3)`. If the directory does
    /// not yet exist, canonicalizes the nearest existing ancestor and appends
    /// the remaining path components.
    private static func canonicalizeDirectory(_ dirPath: String) -> String {
        if let resolved = Darwin.realpath(dirPath, nil) {
            defer { Darwin.free(resolved) }
            return String(cString: resolved)
        }
        let nsDir = dirPath as NSString
        let parent = nsDir.deletingLastPathComponent
        let leaf = nsDir.lastPathComponent
        if parent.isEmpty || parent == dirPath || leaf.isEmpty {
            return dirPath
        }
        let canonicalParent = canonicalizeDirectory(parent)
        return (canonicalParent as NSString).appendingPathComponent(leaf)
    }

    /// Write `pid` to `fd`, checking `ftruncate`, `lseek`, and `write` return
    /// codes. Returns `nil` on success or the failing `errno` value.
    private static func writePID(_ pid: pid_t, to fd: Int32) -> Int32? {
        var truncResult: Int32
        repeat {
            truncResult = Darwin.ftruncate(fd, 0)
        } while truncResult == -1 && errno == EINTR
        if truncResult != 0 {
            return errno
        }

        if Darwin.lseek(fd, 0, SEEK_SET) == -1 {
            return errno
        }

        let bytes = Array("\(pid)\n".utf8)
        var written = 0
        while written < bytes.count {
            let n = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: written), bytes.count - written)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if n == 0 {
                return EIO
            }
            written += n
        }
        return nil
    }

    private static func readPID(from fd: Int32) -> pid_t? {
        guard Darwin.lseek(fd, 0, SEEK_SET) != -1 else { return nil }
        var buf = [UInt8](repeating: 0, count: 64)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0 else { return nil }
        let str = String(decoding: buf[0..<n], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = pid_t(str), pid > 0 else { return nil }
        return pid
    }
}
