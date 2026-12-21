import Foundation
import Logging

/// Result of querying OS peer credentials on an accepted Unix domain socket.
enum PeerCredentialLookup: Equatable, Sendable {
    case resolved(uid: uid_t, gid: gid_t, pid: pid_t)
    case getpeereidFailed(errno: Int32, pid: pid_t?)
}

/// Unix domain socket server that handles multiple client connections
class SocketServer {
    typealias PeerAuthenticator = (Int32) -> PeerCredentialLookup

    /// Default maximum buffered bytes per client before closing on overflow (16 MB).
    static let defaultMaxClientBufferBytes = 16 * 1024 * 1024
    /// Default SO_SNDTIMEO on accepted client sockets so a stalled reader cannot
    /// block writes indefinitely.
    static let defaultSendTimeout: TimeInterval = 5.0

    /// Per-client connection record. Each connection gets its own monotonic
    /// generation and serial write queue so:
    /// - #46: concurrent writers to the SAME client fd never interleave JSONL frames.
    /// - Stalled writes to one client never block RPC replies or closes on other clients.
    /// - A closed-and-reused fd number never receives a stale client's reply.
    private struct ClientConnection {
        let fd: Int32
        let generation: UInt64
        let writeQueue: DispatchQueue
    }

    private let socketPath: String
    private let maxClientBufferBytes: Int
    private let sendTimeout: TimeInterval
    private let peerAuthenticator: PeerAuthenticator

    private let stateLock = NSLock()
    private var serverSocket: Int32?
    private var _isRunning = false
    private var clientSockets: [Int32: ClientConnection] = [:]
    private var nextGeneration: UInt64 = 1

    private let clientQueue = DispatchQueue(label: "com.thegrid.client", attributes: .concurrent)

    weak var messageHandler: MessageHandler?
    weak var eventBroadcaster: EventBroadcaster?

    /// Thread-safe running state.
    var isRunning: Bool {
        stateLock.withLock { _isRunning }
    }

    init(
        socketPath: String,
        logger: Logger? = nil,
        maxClientBufferBytes: Int = SocketServer.defaultMaxClientBufferBytes,
        sendTimeout: TimeInterval = SocketServer.defaultSendTimeout,
        peerAuthenticator: @escaping PeerAuthenticator = SocketServer.defaultPeerAuthenticator
    ) {
        self.socketPath = socketPath
        self.maxClientBufferBytes = maxClientBufferBytes
        self.sendTimeout = sendTimeout
        self.peerAuthenticator = peerAuthenticator
    }

    /// Default OS peer credential lookup using getpeereid + LOCAL_PEERPID.
    static func defaultPeerAuthenticator(_ fd: Int32) -> PeerCredentialLookup {
        var peerPid: pid_t = 0
        var peerLen = socklen_t(MemoryLayout<pid_t>.size)
        let pidOk = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPid, &peerLen) == 0

        var peerUid: uid_t = 0
        var peerGid: gid_t = 0
        guard getpeereid(fd, &peerUid, &peerGid) == 0 else {
            return .getpeereidFailed(errno: errno, pid: pidOk ? peerPid : nil)
        }
        return .resolved(uid: peerUid, gid: peerGid, pid: pidOk ? peerPid : 0)
    }

    /// Start the socket server
    func start() throws {
        // Clean up any existing socket file
        cleanupSocket()

        // Create socket
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw SocketError.socketCreationFailed(errno)
        }

        // Set socket options
        var reuseAddr: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))
        // Inherit SO_NOSIGPIPE on accepted sockets so even a client that disconnects
        // before accept() returns (where setsockopt on the accepted fd fails with EINVAL)
        // cannot raise SIGPIPE on send().
        SocketServer.setNoSigPipe(sock)

        // Bind socket
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        guard socketPath.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(sock)
            throw SocketError.socketPathTooLong
        }

        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            socketPath.withCString { pathPtr in
                strcpy(ptr, pathPtr)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(sock, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard bindResult >= 0 else {
            let err = errno
            close(sock)
            throw SocketError.bindFailed(err)
        }

        // Restrict socket file permissions to owner read/write only (0600) before listen().
        // Fail closed if chmod fails so the socket is never exposed with looser permissions.
        guard chmod(socketPath, mode_t(0o600)) == 0 else {
            let err = errno
            close(sock)
            cleanupSocket()
            throw SocketError.chmodFailed(err)
        }

        // Listen (backlog=128 to handle parallel client connections)
        guard listen(sock, 128) >= 0 else {
            let err = errno
            close(sock)
            cleanupSocket()
            throw SocketError.listenFailed(err)
        }

        stateLock.withLock {
            serverSocket = sock
            _isRunning = true
        }
        Task {
            JSONLogger.shared.log("sock.start", data: ["path": socketPath])
        }

        // Accept connections on background queue
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptConnections(serverSocket: sock)
        }
    }

    /// Stop the socket server
    func stop() {
        let (connectionsToClose, listenSocket): ([ClientConnection], Int32?) = stateLock.withLock {
            _isRunning = false
            let conns = Array(clientSockets.values)
            clientSockets.removeAll()
            let sock = serverSocket
            serverSocket = nil
            return (conns, sock)
        }

        // Close server socket first to unblock accept()
        if let sock = listenSocket {
            _ = shutdown(sock, SHUT_RDWR)
            close(sock)
        }

        // Unblock any in-flight send()/recv(), drain per-client write queues,
        // and then close each fd once (already removed from clientSockets).
        for conn in connectionsToClose {
            _ = shutdown(conn.fd, SHUT_RDWR)
        }
        for conn in connectionsToClose {
            conn.writeQueue.sync {}
            close(conn.fd)
        }

        cleanupSocket()
        Task {
            JSONLogger.shared.log("sock.stop", data: [:])
        }
    }

    /// Remove a client fd from `clientSockets` synchronously under lock BEFORE
    /// closing it, then drain its write queue after `shutdown()` so no in-flight
    /// write can hit a closed-and-reused fd.
    private func closeClientSocket(_ fd: Int32, expectedGeneration: UInt64? = nil) {
        guard let conn = removeClientConnection(fd, expectedGeneration: expectedGeneration) else {
            return
        }
        SocketServer.drainAndClose(conn)
    }

    private func removeClientConnection(_ fd: Int32, expectedGeneration: UInt64? = nil) -> ClientConnection? {
        stateLock.withLock {
            guard let existing = clientSockets[fd] else { return nil }
            if let expectedGeneration, existing.generation != expectedGeneration {
                return nil
            }
            clientSockets.removeValue(forKey: fd)
            return existing
        }
    }

    private func isClientLive(_ fd: Int32, generation: UInt64) -> Bool {
        stateLock.withLock {
            clientSockets[fd]?.generation == generation
        }
    }

    private static func drainAndClose(_ conn: ClientConnection) {
        _ = shutdown(conn.fd, SHUT_RDWR)
        conn.writeQueue.sync {}
        close(conn.fd)
    }

    /// Accept incoming connections
    private func acceptConnections(serverSocket sock: Int32) {
        while isRunning {
            var clientAddr = sockaddr_un()
            var clientAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)

            let clientSocket = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    accept(sock, sockaddrPtr, &clientAddrLen)
                }
            }

            guard clientSocket >= 0 else {
                let err = errno
                if isRunning {
                    if err == EINTR { continue }
                    Task {
                        JSONLogger.shared.log("sock.err", data: ["op": "accept", "errno": Int(err)])
                    }
                    if err == EBADF || err == EINVAL {
                        break
                    }
                }
                continue
            }

            // Authenticate every accepted Unix domain socket peer before reading any bytes.
            // Reject any connection where getpeereid fails, peerUid != geteuid(), or peerPid <= 0.
            let expectedUid = geteuid()
            switch peerAuthenticator(clientSocket) {
            case .getpeereidFailed(let err, let pid):
                close(clientSocket)
                let rejectedPid = Int(pid ?? 0)
                let rejectedErr = Int(err)
                Task {
                    JSONLogger.shared.log("sock.auth.reject", data: [
                        "reason": "getpeereid_failed",
                        "errno": rejectedErr,
                        "pid": rejectedPid,
                        "uid": -1
                    ])
                }
                continue
            case .resolved(let peerUid, let peerGid, let peerPid):
                guard peerUid == expectedUid && peerPid > 0 else {
                    close(clientSocket)
                    let reason = peerUid != expectedUid ? "uid_mismatch" : "invalid_pid"
                    let rejectedPid = Int(peerPid)
                    let rejectedUid = Int(peerUid)
                    let expectedUidInt = Int(expectedUid)
                    Task {
                        JSONLogger.shared.log("sock.auth.reject", data: [
                            "reason": reason,
                            "pid": rejectedPid,
                            "uid": rejectedUid,
                            "expectedUid": expectedUidInt
                        ])
                    }
                    continue
                }
                let pid = Int(peerPid)
                let uid = Int(peerUid)
                let gid = Int(peerGid)
                Task {
                    JSONLogger.shared.log("sock.peer", data: [
                        "pid": pid,
                        "uid": uid,
                        "gid": gid
                    ])
                }
            }

            // #1: SO_NOSIGPIPE on the accepted socket. macOS has no MSG_NOSIGNAL,
            // so without this a write to a client that hung up raises SIGPIPE.
            // With it, send() returns -1/EPIPE which the sock.err branch handles
            // and the server stays alive. If setsockopt fails (e.g. EINVAL because
            // the peer closed before accept() returned), drop the dead socket now.
            guard SocketServer.setNoSigPipe(clientSocket) else {
                close(clientSocket)
                continue
            }

            // Bound blocking send() calls so a stalled reader cannot wedge writes.
            SocketServer.setSendTimeout(clientSocket, timeout: sendTimeout)

            // Register synchronously under lock before spawning handleClient so
            // immediate replies/broadcasts always observe the live connection.
            let generation: UInt64? = stateLock.withLock {
                guard _isRunning else { return nil }
                let gen = nextGeneration
                nextGeneration &+= 1
                let conn = ClientConnection(
                    fd: clientSocket,
                    generation: gen,
                    writeQueue: DispatchQueue(label: "com.thegrid.socket.write.\(clientSocket).\(gen)")
                )
                clientSockets[clientSocket] = conn
                return gen
            }

            guard let generation else {
                close(clientSocket)
                break
            }

            // Log client connect event
            Task {
                JSONLogger.shared.log("sock.connect", data: ["cid": clientSocket])
            }

            // Handle client on separate queue
            clientQueue.async { [weak self] in
                self?.handleClient(socket: clientSocket, generation: generation)
            }
        }
    }

    /// Handle communication with a single client
    private func handleClient(socket: Int32, generation: UInt64) {
        defer {
            closeClientSocket(socket, expectedGeneration: generation)

            // Log client disconnect event
            Task {
                JSONLogger.shared.log("sock.disconnect", data: ["cid": socket])
            }
        }

        var buffer = Data()
        let readSize = 4096

        while isRunning && isClientLive(socket, generation: generation) {
            var chunk = [UInt8](repeating: 0, count: readSize)
            let bytesRead = recv(socket, &chunk, readSize, 0)

            if bytesRead < 0 {
                if errno == EINTR && isRunning && isClientLive(socket, generation: generation) {
                    continue
                }
                break
            }
            if bytesRead == 0 {
                // Connection closed
                break
            }

            if buffer.count + bytesRead > maxClientBufferBytes {
                let totalBytes = buffer.count + bytesRead
                let limit = maxClientBufferBytes
                Task {
                    JSONLogger.shared.log("sock.err", data: [
                        "op": "recv",
                        "socket": socket,
                        "reason": "buffer_overflow",
                        "bytes": totalBytes,
                        "limit": limit
                    ])
                }
                break
            }

            buffer.append(contentsOf: chunk[0..<bytesRead])

            // Process complete messages (newline-delimited JSON)
            while let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let messageData = buffer[..<newlineIndex]
                buffer.removeSubrange(...newlineIndex)

                if !messageData.isEmpty {
                    processMessage(data: messageData, clientSocket: socket, generation: generation)
                }
            }
        }
    }

    /// Process a received message
    private func processMessage(data: Data, clientSocket: Int32, generation: UInt64) {
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let message = try decoder.decode(Message.self, from: data)

            switch message.type {
            case .request:
                if let request = message.request {
                    handleRequest(request, clientSocket: clientSocket, generation: generation)
                }
            case .event:
                // Clients can send events too (for future use)
                if let event = message.event {
                    eventBroadcaster?.broadcast(event: event, excludeSocket: clientSocket)
                }
            case .response:
                // Responses from client (not typical in server mode, but supported)
                Task {
                    JSONLogger.shared.log("warn.client_response", data: ["socket": clientSocket])
                }
            }
        } catch {
            Task {
                JSONLogger.shared.log("msg.err", data: ["op": "parse", "socket": clientSocket, "error": "\(error)"])
            }

            // Send error response if possible
            let errorResponse = Response(
                id: "unknown",
                error: ErrorInfo(code: -32700, message: "Parse error: \(error.localizedDescription)")
            )
            sendMessage(Message(response: errorResponse), to: clientSocket, expectedGeneration: generation)
        }
    }

    /// Handle a request from a client
    private func handleRequest(_ request: Request, clientSocket: Int32, generation: UInt64) {
        guard let handler = messageHandler else {
            let errorResponse = Response(
                id: request.id,
                error: ErrorInfo(code: -32603, message: "Internal error: No message handler")
            )
            sendMessage(Message(response: errorResponse), to: clientSocket, expectedGeneration: generation)
            return
        }

        handler.handle(request: request) { [weak self] response in
            self?.sendMessage(Message(response: response), to: clientSocket, expectedGeneration: generation)
        }
    }

    /// Enable SO_NOSIGPIPE on a socket fd so a write to a hung-up peer returns
    /// EPIPE instead of raising a fatal SIGPIPE (#1).
    /// Returns true if setsockopt succeeded.
    @discardableResult
    static func setNoSigPipe(_ fd: Int32) -> Bool {
        var on: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    /// Set SO_SNDTIMEO on a socket fd so a stalled peer cannot block send() forever.
    static func setSendTimeout(_ fd: Int32, timeout: TimeInterval) {
        let clamped = max(0.001, timeout)
        let sec = Int(clamped)
        let usec = Int32((clamped - Double(sec)) * 1_000_000)
        var tv = timeval(tv_sec: sec, tv_usec: usec)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Send a message to a specific client. Serialized per-client through
    /// writeQueue (#46) so frames cannot interleave, and written via a
    /// full-write loop so a partial send() never truncates a JSONL frame.
    func sendMessage(_ message: Message, to socket: Int32) {
        sendMessage(message, to: socket, expectedGeneration: nil)
    }

    private func sendMessage(_ message: Message, to socket: Int32, expectedGeneration: UInt64?) {
        let bytes: [UInt8]
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var data = try encoder.encode(message)
            data.append(UInt8(ascii: "\n"))
            bytes = [UInt8](data)
        } catch {
            Task {
                JSONLogger.shared.log("msg.err", data: ["op": "encode", "error": "\(error)"])
            }
            return
        }

        let conn: ClientConnection? = stateLock.withLock {
            guard let existing = clientSockets[socket] else { return nil }
            if let expectedGeneration, existing.generation != expectedGeneration {
                return nil
            }
            return existing
        }
        guard let conn else { return }

        // Serialize all writes for this client fd. Re-check membership and
        // generation under lock right before writing so a closed-and-reused fd
        // never receives a stale client's frame.
        conn.writeQueue.sync {
            let isLive: Bool = stateLock.withLock {
                guard let current = clientSockets[socket] else { return false }
                return current.generation == conn.generation
            }
            guard isLive else { return }

            let result = FullWrite.writeAll(bytes, retryOnWouldBlock: false) { ptr, len in
                let n = send(socket, ptr, len, 0)
                return (n, errno)
            }
            switch result {
            case .ok:
                break
            case .disconnected:
                // Peer hung up between request and reply (#1). Not fatal —
                // drop the frame; handleClient's recv loop will reap the fd.
                Task {
                    JSONLogger.shared.log("sock.err", data: ["op": "send", "socket": socket, "reason": "disconnected"])
                }
            case .failed(let err):
                // Detach immediately under lock so no queued or future write can
                // append to a half-written JSONL frame or stall again on SO_SNDTIMEO.
                // Shutdown, drain writeQueue, and close the fd asynchronously outside
                // writeQueue to avoid deadlocking writeQueue.sync.
                if let removed = removeClientConnection(socket, expectedGeneration: conn.generation) {
                    DispatchQueue.global(qos: .utility).async {
                        SocketServer.drainAndClose(removed)
                    }
                }
                Task {
                    JSONLogger.shared.log("sock.err", data: ["op": "send", "socket": socket, "errno": Int(err)])
                }
            }
        }
    }

    /// Broadcast a message to all connected clients.
    /// Snapshots `clientSockets` before iterating so a stalled reader cannot
    /// hold the socket lock or block other clients' RPC replies.
    func broadcast(_ message: Message) {
        let snapshot: [ClientConnection] = stateLock.withLock {
            Array(clientSockets.values)
        }
        for conn in snapshot {
            sendMessage(message, to: conn.fd, expectedGeneration: conn.generation)
        }
    }

    /// Get all connected client sockets
    func getClientSockets() -> [Int32] {
        return stateLock.withLock {
            Array(clientSockets.keys)
        }
    }

    /// Clean up socket file
    private func cleanupSocket() {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: socketPath) {
            try? fileManager.removeItem(atPath: socketPath)
        }
    }
}

/// Socket server errors
enum SocketError: Error {
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case chmodFailed(Int32)
    case listenFailed(Int32)
    case socketPathTooLong

    var localizedDescription: String {
        switch self {
        case .socketCreationFailed(let errno):
            return "Failed to create socket: \(String(cString: strerror(errno)))"
        case .bindFailed(let errno):
            return "Failed to bind socket: \(String(cString: strerror(errno)))"
        case .chmodFailed(let errno):
            return "Failed to set socket permissions (0600): \(String(cString: strerror(errno)))"
        case .listenFailed(let errno):
            return "Failed to listen on socket: \(String(cString: strerror(errno)))"
        case .socketPathTooLong:
            return "Socket path is too long"
        }
    }
}
