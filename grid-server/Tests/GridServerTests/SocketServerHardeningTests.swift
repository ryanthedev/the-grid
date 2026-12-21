import XCTest
import Foundation
@testable import GridServer

/// Unit tests covering P1 SocketServer hardening:
/// 1) Concurrent close + send and FD-reuse stale-response prevention
/// 2) Per-client buffer cap / oversized frame rejection
/// 3) Stalled-client broadcast isolation (SO_SNDTIMEO + snapshotted broadcast + per-client write queue)
/// 4) Thread-safe `isRunning` state and `FullWrite` timeout handling
final class SocketServerHardeningTests: XCTestCase {

    // MARK: - Socket Test Helpers

    private func makeTempSocketPath() -> String {
        let suffix = UUID().uuidString.prefix(8)
        return "/tmp/gs-harden-\(suffix).sock"
    }

    private func connectClient(to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0, "client socket() must succeed")
        SocketServer.setNoSigPipe(fd)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            path.withCString { strcpy(ptr, $0) }
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            let err = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return fd
    }

    private func setRecvTimeout(_ fd: Int32, timeout: TimeInterval) {
        let sec = Int(timeout)
        let usec = Int32((timeout - Double(sec)) * 1_000_000)
        var tv = timeval(tv_sec: sec, tv_usec: usec)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func encodeLine(_ message: Message) throws -> [UInt8] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(message)
        data.append(UInt8(ascii: "\n"))
        return [UInt8](data)
    }

    @discardableResult
    private func sendAll(_ bytes: [UInt8], to fd: Int32) -> WriteResult {
        return FullWrite.writeAll(bytes, retryOnWouldBlock: false) { ptr, len in
            let n = send(fd, ptr, len, 0)
            return (n, errno)
        }
    }

    private func readLine(from fd: Int32, timeout: TimeInterval = 2.0) -> Data? {
        setRecvTimeout(fd, timeout: timeout)
        var data = Data()
        var byte: UInt8 = 0
        while true {
            let n = recv(fd, &byte, 1, 0)
            if n == 1 {
                if byte == UInt8(ascii: "\n") {
                    return data
                }
                data.append(byte)
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return data.isEmpty ? nil : data
            }
        }
    }

    private func decodeMessage(_ data: Data) throws -> Message {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Message.self, from: data)
    }

    private func waitUntil(timeout: TimeInterval = 2.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            usleep(5_000)
        }
        return predicate()
    }

    // MARK: - 1. Concurrent Close + Send & FD-Reuse Safety

    func testConcurrentCloseAndSendStress() throws {
        let path = makeTempSocketPath()
        let server = SocketServer(socketPath: path, sendTimeout: 0.25)
        try server.start()
        defer { server.stop() }

        let sendQueue = DispatchQueue(label: "test.concurrent.send", attributes: .concurrent)
        let group = DispatchGroup()
        let eventMsg = Message(event: Event(eventType: "test.ping", data: AnyCodable(["n": 1])))

        for _ in 0..<30 {
            let clientFd = try connectClient(to: path)
            XCTAssertTrue(waitUntil(timeout: 1.0) { !server.getClientSockets().isEmpty })

            let serverFds = server.getClientSockets()
            for sfd in serverFds {
                group.enter()
                sendQueue.async {
                    for _ in 0..<10 {
                        server.sendMessage(eventMsg, to: sfd)
                    }
                    group.leave()
                }
            }

            group.enter()
            sendQueue.async {
                server.broadcast(eventMsg)
                group.leave()
            }

            // Close client concurrently while sends/broadcasts are in flight.
            close(clientFd)
        }

        XCTAssertEqual(group.wait(timeout: .now() + 5.0), .success, "concurrent close+send must not deadlock")
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { server.getClientSockets().isEmpty },
            "all closed client sockets must be reaped"
        )
    }

    func testStaleResponseNeverDeliveredToReusedFD() throws {
        let path = makeTempSocketPath()
        let handler = MessageHandler()
        let server = SocketServer(socketPath: path, sendTimeout: 0.5)
        server.messageHandler = handler

        let lock = NSLock()
        var capturedCompletion: ((Response) -> Void)?
        let requestCaptured = expectation(description: "delayed request captured")

        handler.register(method: "test.delayed") { _, completion in
            lock.withLock {
                capturedCompletion = completion
            }
            requestCaptured.fulfill()
        }
        handler.register(method: "test.echo") { request, completion in
            completion(Response(id: request.id, result: AnyCodable(["echo": request.id])))
        }
        handler.finalizeRegistration()

        try server.start()
        defer { server.stop() }

        // 1. Client A connects and sends a request whose reply will be delayed.
        let clientA = try connectClient(to: path)
        let reqA = Message(request: Request(id: "stale-A", method: "test.delayed"))
        XCTAssertEqual(sendAll(try encodeLine(reqA), to: clientA), .ok)

        wait(for: [requestCaptured], timeout: 2.0)

        // 2. Client A disconnects BEFORE its reply is sent.
        close(clientA)
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { server.getClientSockets().isEmpty },
            "server must remove Client A's fd before closing it"
        )

        // 3. Client B connects (kernel typically reuses the exact same fd number).
        let clientB = try connectClient(to: path)
        defer { close(clientB) }
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { server.getClientSockets().count == 1 },
            "Client B must be registered"
        )

        // 4. Now fire Client A's stale completion. Even if Client B reused
        // Client A's fd, Client B MUST NOT receive Client A's stale response.
        let staleCompletion = lock.withLock { capturedCompletion }
        XCTAssertNotNil(staleCompletion)
        staleCompletion?(Response(id: "stale-A", result: AnyCodable(["from": "A"])))

        // 5. Client B sends its own RPC; the very first frame it receives must
        // be its own reply ("fresh-B"), never "stale-A".
        let reqB = Message(request: Request(id: "fresh-B", method: "test.echo"))
        XCTAssertEqual(sendAll(try encodeLine(reqB), to: clientB), .ok)

        guard let line = readLine(from: clientB, timeout: 2.0) else {
            XCTFail("Client B must receive its own response")
            return
        }
        let reply = try decodeMessage(line)
        XCTAssertEqual(reply.type, .response)
        XCTAssertEqual(reply.response?.id, "fresh-B",
                       "Client B must never receive Client A's stale response on a reused fd")
    }

    // MARK: - 2. Oversized Frame Rejection

    func testDefaultMaxClientBufferIs16MB() {
        XCTAssertEqual(SocketServer.defaultMaxClientBufferBytes, 16 * 1024 * 1024)
    }

    func testOversizedFrameClosesConnectionAndKeepsServerHealthy() throws {
        let path = makeTempSocketPath()
        let handler = MessageHandler()
        handler.register(method: "test.ping") { request, completion in
            completion(Response(id: request.id, result: AnyCodable(["ok": true])))
        }
        handler.finalizeRegistration()

        let cap = 32 * 1024 // 32 KB cap for fast deterministic test
        let server = SocketServer(socketPath: path, maxClientBufferBytes: cap, sendTimeout: 0.5)
        server.messageHandler = handler
        try server.start()
        defer { server.stop() }

        // Attacker connects and streams > cap bytes without any newline.
        let attacker = try connectClient(to: path)
        defer { close(attacker) }
        XCTAssertTrue(waitUntil(timeout: 1.0) { server.getClientSockets().count == 1 })

        let chunk = [UInt8](repeating: UInt8(ascii: "A"), count: 8192)
        for _ in 0..<8 { // up to 64 KB > 32 KB cap
            let res = sendAll(chunk, to: attacker)
            if res != .ok { break }
        }

        // Server must close the overflowing client and remove it from clientSockets.
        XCTAssertTrue(
            waitUntil(timeout: 2.0) { server.getClientSockets().isEmpty },
            "overflowing client must be disconnected and removed"
        )

        // Confirm EOF on attacker socket.
        setRecvTimeout(attacker, timeout: 1.0)
        var probe: UInt8 = 0
        let n = recv(attacker, &probe, 1, 0)
        XCTAssertLessThanOrEqual(n, 0, "attacker socket must see EOF/error after overflow close")

        // A healthy client must still be able to connect and complete an RPC.
        let healthy = try connectClient(to: path)
        defer { close(healthy) }

        let req = Message(request: Request(id: "healthy-1", method: "test.ping"))
        XCTAssertEqual(sendAll(try encodeLine(req), to: healthy), .ok)

        guard let line = readLine(from: healthy, timeout: 2.0) else {
            XCTFail("healthy client must still receive response after attacker overflow")
            return
        }
        let reply = try decodeMessage(line)
        XCTAssertEqual(reply.response?.id, "healthy-1")
    }

    // MARK: - 3. Stalled-Client Broadcast Isolation

    func testStalledClientDoesNotDeadlockBroadcastOrBlockHealthyClientRPC() throws {
        let path = makeTempSocketPath()
        let handler = MessageHandler()
        handler.register(method: "test.echo") { request, completion in
            completion(Response(id: request.id, result: AnyCodable(["id": request.id])))
        }
        handler.finalizeRegistration()

        // Short SO_SNDTIMEO so the stalled-reader timeout triggers quickly in tests.
        let server = SocketServer(socketPath: path, sendTimeout: 0.2)
        server.messageHandler = handler
        try server.start()
        defer { server.stop() }

        // Client 1: stalled reader — never calls recv(). Shrink its SO_RCVBUF so
        // the kernel socket buffer fills up quickly on a single large broadcast.
        let stalled = try connectClient(to: path)
        defer { close(stalled) }
        var smallBuf: Int32 = 4096
        setsockopt(stalled, SOL_SOCKET, SO_RCVBUF, &smallBuf, socklen_t(MemoryLayout<Int32>.size))

        XCTAssertTrue(waitUntil(timeout: 1.0) { server.getClientSockets().count == 1 })
        let stalledServerFd = server.getClientSockets()[0]

        // Client 2: healthy client that reads broadcasts AND sends RPCs.
        let healthy = try connectClient(to: path)
        defer { close(healthy) }
        var healthyBuf: Int32 = 256 * 1024
        setsockopt(healthy, SOL_SOCKET, SO_RCVBUF, &healthyBuf, socklen_t(MemoryLayout<Int32>.size))
        XCTAssertTrue(waitUntil(timeout: 1.0) { server.getClientSockets().count == 2 })

        // Kick off a large broadcast on a background queue. The 64 KB payload
        // exceeds the stalled client's kernel buffer and triggers SO_SNDTIMEO (0.2s),
        // which must disconnect the stalled client without holding stateLock or
        // blocking Client 2's RPC replies.
        let bigPayload = String(repeating: "X", count: 64 * 1024)
        let broadcastDone = expectation(description: "broadcast completes despite stalled client")
        let markerEvent = Message(event: Event(eventType: "test.isolated", data: AnyCodable(["blob": bigPayload])))
        DispatchQueue.global().async {
            server.broadcast(markerEvent)
            broadcastDone.fulfill()
        }

        // Concurrently issue an RPC on Client 2.
        let req = Message(request: Request(id: "rpc-during-stall", method: "test.echo"))
        XCTAssertEqual(sendAll(try encodeLine(req), to: healthy), .ok)

        // Read frames on Client 2 until we have observed BOTH the RPC reply and
        // the broadcast event (order depends on scheduling).
        var gotRPC = false
        var gotBroadcast = false
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && (!gotRPC || !gotBroadcast) {
            guard let line = readLine(from: healthy, timeout: 1.5) else { break }
            let msg = try decodeMessage(line)
            if msg.type == .response && msg.response?.id == "rpc-during-stall" {
                gotRPC = true
            } else if msg.type == .event && msg.event?.eventType == "test.isolated" {
                gotBroadcast = true
            }
        }

        wait(for: [broadcastDone], timeout: 3.0)
        XCTAssertTrue(gotRPC, "healthy client must receive its RPC reply even when another client is stalled")
        XCTAssertTrue(gotBroadcast, "healthy client must receive the broadcast even when another client is stalled")

        // Stalled client must be disconnected and removed after its send times out
        // so a partial JSONL frame cannot corrupt the stream and future broadcasts
        // do not stall again.
        XCTAssertTrue(
            waitUntil(timeout: 2.0) {
                let live = server.getClientSockets()
                return !live.contains(stalledServerFd) && live.count == 1
            },
            "stalled client must be disconnected after send timeout"
        )

        // Drain any bytes buffered before the timeout and verify the server closed the socket.
        setRecvTimeout(stalled, timeout: 0.5)
        var drainBuf = [UInt8](repeating: 0, count: 4096)
        var sawEOF = false
        for _ in 0..<64 {
            let n = recv(stalled, &drainBuf, drainBuf.count, 0)
            if n == 0 {
                sawEOF = true
                break
            } else if n < 0 {
                if errno == EINTR { continue }
                sawEOF = true
                break
            }
        }
        XCTAssertTrue(sawEOF, "stalled client socket must see EOF/close after send timeout")

        // Subsequent broadcasts must complete promptly (no longer stalling for SO_SNDTIMEO)
        // and still be delivered to the healthy client.
        let followUpEvent = Message(event: Event(eventType: "test.after_stall", data: AnyCodable(["ok": true])))
        let followUpStart = Date()
        server.broadcast(followUpEvent)
        let followUpElapsed = Date().timeIntervalSince(followUpStart)
        XCTAssertLessThan(
            followUpElapsed,
            0.15,
            "subsequent broadcasts must complete promptly without stalling on the disconnected client"
        )

        guard let followUpLine = readLine(from: healthy, timeout: 1.0) else {
            XCTFail("healthy client must still receive broadcasts promptly after stalled client disconnects")
            return
        }
        let followUpMsg = try decodeMessage(followUpLine)
        XCTAssertEqual(followUpMsg.type, .event)
        XCTAssertEqual(followUpMsg.event?.eventType, "test.after_stall")
    }

    // MARK: - 4. isRunning Thread Safety & FullWrite WouldBlock Behavior

    func testIsRunningTransitionsAndConcurrentReads() throws {
        let path = makeTempSocketPath()
        let server = SocketServer(socketPath: path)
        XCTAssertFalse(server.isRunning)

        try server.start()
        XCTAssertTrue(server.isRunning)

        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global().async {
                for _ in 0..<200 {
                    _ = server.isRunning
                }
                group.leave()
            }
        }

        server.stop()
        XCTAssertEqual(group.wait(timeout: .now() + 2.0), .success)
        XCTAssertFalse(server.isRunning)

        // Idempotent second stop.
        server.stop()
        XCTAssertFalse(server.isRunning)
    }

    func testFullWriteReturnsFailedOnWouldBlockWhenRetryDisabled() {
        var calls = 0
        let result = FullWrite.writeAll([1, 2, 3, 4], retryOnWouldBlock: false) { _, _ in
            calls += 1
            return (-1, EAGAIN)
        }
        XCTAssertEqual(result, .failed(EAGAIN))
        XCTAssertEqual(calls, 1, "must not retry EAGAIN when SO_SNDTIMEO timeout semantics apply")
    }

    // MARK: - 5. Socket Permissions (0600) & Peer Authentication

    func testSocketFilePermissionsAre0600OnStart() throws {
        let path = makeTempSocketPath()
        let server = SocketServer(socketPath: path)
        try server.start()
        defer { server.stop() }

        var st = stat()
        XCTAssertEqual(stat(path, &st), 0, "socket file must exist after start()")
        let mode = st.st_mode & 0o777
        XCTAssertEqual(mode, mode_t(0o600), "socket file permissions must be 0600, got 0o\(String(mode, radix: 8))")
    }

    func testPeerAuthRejectsUidMismatchBeforeReadingBytes() throws {
        let path = makeTempSocketPath()
        let handler = MessageHandler()
        let lock = NSLock()
        var handlerCalled = false
        handler.register(method: "test.secret") { request, completion in
            lock.withLock { handlerCalled = true }
            completion(Response(id: request.id, result: AnyCodable(["ok": true])))
        }
        handler.finalizeRegistration()

        let mismatchedUid = geteuid() &+ 1
        let server = SocketServer(
            socketPath: path,
            sendTimeout: 0.5,
            peerAuthenticator: { _ in
                .resolved(uid: mismatchedUid, gid: getegid(), pid: getpid())
            }
        )
        server.messageHandler = handler
        try server.start()
        defer { server.stop() }

        let client = try connectClient(to: path)
        defer { close(client) }

        // Attempt to send an RPC frame; server must reject on accept before reading bytes.
        let req = Message(request: Request(id: "unauth-1", method: "test.secret"))
        _ = sendAll(try encodeLine(req), to: client)

        setRecvTimeout(client, timeout: 1.0)
        var probe: UInt8 = 0
        while true {
            errno = 0
            let n = recv(client, &probe, 1, 0)
            if n < 0 && errno == EINTR {
                continue
            }
            if n == 0 {
                break
            } else if n < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    XCTFail("recv() timed out with EAGAIN/EWOULDBLOCK (\(err)); server did not close unauthorized peer")
                } else {
                    let allowed: Set<Int32> = [ECONNRESET, EPIPE, ENOTCONN]
                    XCTAssertTrue(
                        allowed.contains(err),
                        "expected EOF or ECONNRESET/EPIPE/ENOTCONN on rejected peer, got errno \(err) (\(String(cString: strerror(err))))"
                    )
                }
                break
            } else {
                XCTFail("expected rejected peer to receive 0 bytes, got \(n)")
                break
            }
        }
        XCTAssertTrue(server.getClientSockets().isEmpty, "rejected peer must never be registered")
        XCTAssertFalse(lock.withLock { handlerCalled }, "RPC handler must never be invoked for rejected peer")
    }
}
