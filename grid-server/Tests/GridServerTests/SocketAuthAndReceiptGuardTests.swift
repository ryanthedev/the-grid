import CoreGraphics
import Foundation
import XCTest
@testable import GridServer

// MARK: - Test Fakes

private final class FakeReceiptStateProvider: StateProvider, ObserveFreshnessProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _state: WindowManagerState
    private var _getStateCalls = 0
    private var _onGetState: ((Int) -> Void)?

    init(state: WindowManagerState) {
        self._state = state
    }

    var onGetState: ((Int) -> Void)? {
        get { lock.withLock { _onGetState } }
        set { lock.withLock { _onGetState = newValue } }
    }

    func setState(_ state: WindowManagerState) {
        lock.withLock { _state = state }
    }

    func currentFreshnessSnapshot() -> ObserveFreshnessSnapshot {
        ObserveFreshnessSnapshot(state: lock.withLock { _state })
    }

    func getState() async -> WindowManagerState {
        let (state, count, hook) = lock.withLock { () -> (WindowManagerState, Int, ((Int) -> Void)?) in
            _getStateCalls += 1
            return (_state, _getStateCalls, _onGetState)
        }
        hook?(count)
        return state
    }

    func refreshWindowAXProperties(_ windowID: UInt32) async -> WindowState? {
        nil
    }
}

private final class FakeInputSynthesizer: InputSynthesizing, @unchecked Sendable {
    enum Action: Equatable {
        case move(CGPoint)
        case click(CGPoint?, MouseButton, Int)
        case drag(CGPoint, CGPoint, MouseButton, Int)
        case scroll(CGPoint?, Int, Int)
        case type(String)
        case press(KeyCombo, Int)
    }

    let queue = DispatchQueue(label: "test.fake.input.synthesizer")
    var displayFrames: [CGRect] = []

    private let lock = NSLock()
    private var _currentPosition: CGPoint = .zero
    private var _actions: [Action] = []

    var currentPosition: CGPoint {
        get { lock.withLock { _currentPosition } }
        set { lock.withLock { _currentPosition = newValue } }
    }

    var actions: [Action] {
        lock.withLock { _actions }
    }

    func position() -> CGPoint {
        currentPosition
    }

    func move(to point: CGPoint) throws {
        lock.withLock {
            _currentPosition = point
            _actions.append(.move(point))
        }
    }

    func click(at point: CGPoint?, button: MouseButton, count: Int, flags: CGEventFlags, freshnessCheck: (() -> Bool)? = nil) throws -> CGPoint {
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        let resolved = point ?? currentPosition
        lock.withLock {
            _currentPosition = resolved
            _actions.append(.click(point, button, count))
        }
        return resolved
    }

    func drag(from: CGPoint, to: CGPoint, button: MouseButton, steps: Int, flags: CGEventFlags, freshnessCheck: (() -> Bool)? = nil) throws {
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        lock.withLock {
            _currentPosition = to
            _actions.append(.drag(from, to, button, steps))
        }
    }

    func scroll(at point: CGPoint?, dx: Int, dy: Int, flags: CGEventFlags, freshnessCheck: (() -> Bool)? = nil) throws -> CGPoint {
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        let resolved = point ?? currentPosition
        lock.withLock {
            _currentPosition = resolved
            _actions.append(.scroll(point, dx, dy))
        }
        return resolved
    }

    func type(_ text: String, stillFocused: (() -> Bool)?, pid: pid_t?, freshnessCheck: (() -> Bool)? = nil) throws {
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        lock.withLock {
            _actions.append(.type(text))
        }
    }

    func press(_ combo: KeyCombo, count: Int, stillFocused: (() -> Bool)?, pid: pid_t?, freshnessCheck: (() -> Bool)? = nil) throws {
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        lock.withLock {
            _actions.append(.press(combo, count))
        }
    }
}

// MARK: - Tests

final class SocketAuthAndReceiptGuardTests: XCTestCase {

    // MARK: - Socket Helpers

    private func makeTempSocketPath() -> String {
        "/tmp/gs-auth-\(UUID().uuidString.prefix(8)).sock"
    }

    private func connectClient(to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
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
        FullWrite.writeAll(bytes, retryOnWouldBlock: false) { ptr, len in
            (send(fd, ptr, len, 0), errno)
        }
    }

    private func readLine(from fd: Int32, timeout: TimeInterval = 2.0) -> Data? {
        setRecvTimeout(fd, timeout: timeout)
        var data = Data()
        var byte: UInt8 = 0
        while true {
            let n = recv(fd, &byte, 1, 0)
            if n == 1 {
                if byte == UInt8(ascii: "\n") { return data }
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

    /// Assert that the server closed an unauthorized peer socket immediately:
    /// `recv()` must return 0 (EOF) or fail with ECONNRESET / EPIPE / ENOTCONN.
    /// Explicitly fails if `recv()` times out with EAGAIN / EWOULDBLOCK or returns bytes.
    private func assertPeerRejectedByClose(
        _ fd: Int32,
        timeout: TimeInterval = 1.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        setRecvTimeout(fd, timeout: timeout)
        var probe: UInt8 = 0
        while true {
            errno = 0
            let n = recv(fd, &probe, 1, 0)
            if n < 0 && errno == EINTR {
                continue
            }
            if n == 0 {
                return
            }
            if n < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    XCTFail(
                        "recv() timed out with EAGAIN/EWOULDBLOCK (\(err)); server did not close unauthorized peer",
                        file: file,
                        line: line
                    )
                    return
                }
                let allowedCloseErrors: Set<Int32> = [ECONNRESET, EPIPE, ENOTCONN]
                XCTAssertTrue(
                    allowedCloseErrors.contains(err),
                    "expected EOF or ECONNRESET/EPIPE/ENOTCONN on rejected peer, got errno \(err) (\(String(cString: strerror(err))))",
                    file: file,
                    line: line
                )
                return
            }
            XCTFail("expected rejected peer to receive 0 bytes, got \(n)", file: file, line: line)
            return
        }
    }

    // MARK: - Receipt / RPC Helpers

    private func makeState(
        displays: [DisplayState]
    ) -> WindowManagerState {
        var state = WindowManagerState()
        state.displays = displays
        return state
    }

    private func makePrimaryDisplay(uuid: String = "DISP-PRIMARY", spaceID: UInt64 = 42) -> DisplayState {
        DisplayState(
            uuid: uuid,
            currentSpaceID: spaceID,
            spaces: [spaceID],
            displayID: 1,
            name: "Built-in Retina",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 875),
            backingScaleFactor: 2.0,
            isMain: true
        )
    }

    private func makeNegativeSecondaryDisplay(uuid: String = "DISP-LEFT", spaceID: UInt64 = 77) -> DisplayState {
        DisplayState(
            uuid: uuid,
            currentSpaceID: spaceID,
            spaces: [spaceID],
            displayID: 2,
            name: "External Left",
            frame: CGRect(x: -1920, y: -200, width: 1920, height: 1080),
            visibleFrame: CGRect(x: -1920, y: -200, width: 1920, height: 1080),
            backingScaleFactor: 2.0,
            isMain: false
        )
    }

    private func makeReceiptDict(
        receiptId: String = "rcpt-001",
        geometryRevision: Any = 5,
        policyRevision: Any = 2,
        displayKey: String = "displayUuid",
        displayUuid: String = "DISP-PRIMARY",
        spaceKey: String = "spaceId",
        spaceId: Any = 42,
        sourceRectPt: [String: Any] = ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 900.0],
        imagePx: [String: Any] = ["width": 2880.0, "height": 1800.0],
        scale: Any = 2.0,
        redactions: [[String: Any]] = [],
        staleAfterMs: Any = 5000,
        ptsNs: Any = 123_456_789_000
    ) -> [String: Any] {
        return [
            "receiptId": receiptId,
            "geometryRevision": geometryRevision,
            "policyRevision": policyRevision,
            displayKey: displayUuid,
            spaceKey: spaceId,
            "sourceRectPt": sourceRectPt,
            "imagePx": imagePx,
            "scale": scale,
            "redactions": redactions,
            "staleAfterMs": staleAfterMs,
            "ptsNs": ptsNs
        ]
    }

    private func makeConfiguredHandler(
        displays: [DisplayState],
        revision: Int
    ) -> (MessageHandler, FakeInputSynthesizer, FakeReceiptStateProvider, GridGeometryNotifier) {
        let handler = MessageHandler()
        let synth = FakeInputSynthesizer()
        let stateProvider = FakeReceiptStateProvider(state: makeState(displays: displays))
        let notifier = GridGeometryNotifier()
        for _ in 0..<revision {
            notifier.notifyGeometryChanged(reason: "test.setup")
        }
        handler.inputSynthesizer = synth
        handler.inputStateProvider = stateProvider
        handler.geometryNotifier = notifier
        handler.finalizeRegistration()
        return (handler, synth, stateProvider, notifier)
    }

    private func dispatchRPC(
        _ handler: MessageHandler,
        method: String,
        params: [String: Any]
    ) -> Response {
        let exp = expectation(description: "rpc \(method)")
        var captured: Response?
        let request = Request(
            id: "req-\(UUID().uuidString.prefix(6))",
            method: method,
            params: params.mapValues { AnyCodable($0) }
        )
        handler.handle(request: request) { response in
            captured = response
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)
        return captured!
    }

    // MARK: - 1. Socket Permissions & Peer Authentication

    func testSocketStartSets0600Permissions() throws {
        let path = makeTempSocketPath()
        let server = SocketServer(socketPath: path)
        try server.start()
        defer { server.stop() }

        var st = stat()
        XCTAssertEqual(stat(path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, mode_t(0o600), "socket must be chmod 0600")
    }

    func testDefaultPeerAuthenticatorAcceptsSameUidClient() throws {
        let path = makeTempSocketPath()
        let handler = MessageHandler()
        handler.register(method: "test.ping") { req, completion in
            completion(Response(id: req.id, result: AnyCodable(["pong": true])))
        }
        handler.finalizeRegistration()

        let server = SocketServer(socketPath: path, sendTimeout: 0.5)
        server.messageHandler = handler
        try server.start()
        defer { server.stop() }

        let client = try connectClient(to: path)
        defer { close(client) }

        let req = Message(request: Request(id: "same-uid-1", method: "test.ping"))
        XCTAssertEqual(sendAll(try encodeLine(req), to: client), .ok)

        guard let line = readLine(from: client, timeout: 2.0) else {
            XCTFail("same-UID client must receive response")
            return
        }
        let reply = try decodeMessage(line)
        XCTAssertEqual(reply.response?.id, "same-uid-1")
        XCTAssertNil(reply.response?.error)
    }

    func testPeerAuthRejectsUidMismatchAndLogsEventBeforeReadingBytes() throws {
        let path = makeTempSocketPath()
        let handler = MessageHandler()
        let stateLock = NSLock()
        var handlerInvoked = false
        var sawRejectLog = false

        handler.register(method: "test.ping") { req, completion in
            stateLock.withLock { handlerInvoked = true }
            completion(Response(id: req.id, result: AnyCodable(["pong": true])))
        }
        handler.finalizeRegistration()

        let prevObserver = JSONLogger.shared._test_observer
        JSONLogger.shared._test_observer = { ev in
            if ev == "sock.auth.reject" {
                stateLock.withLock { sawRejectLog = true }
            }
        }
        defer { JSONLogger.shared._test_observer = prevObserver }

        let server = SocketServer(
            socketPath: path,
            sendTimeout: 0.5,
            peerAuthenticator: { _ in
                .resolved(uid: geteuid() &+ 42, gid: getegid(), pid: getpid())
            }
        )
        server.messageHandler = handler
        try server.start()
        defer { server.stop() }

        let client = try connectClient(to: path)
        defer { close(client) }

        _ = sendAll(try encodeLine(Message(request: Request(id: "bad-uid", method: "test.ping"))), to: client)

        assertPeerRejectedByClose(client, timeout: 1.0)
        XCTAssertTrue(waitUntil(timeout: 1.0) { stateLock.withLock { sawRejectLog } }, "must log sock.auth.reject")
        XCTAssertTrue(server.getClientSockets().isEmpty)
        XCTAssertFalse(stateLock.withLock { handlerInvoked }, "must reject before reading any bytes")
    }

    func testPeerAuthRejectsGetpeereidFailureBeforeReadingBytes() throws {
        let path = makeTempSocketPath()
        let handler = MessageHandler()
        let stateLock = NSLock()
        var handlerInvoked = false
        var sawRejectLog = false

        handler.register(method: "test.ping") { req, completion in
            stateLock.withLock { handlerInvoked = true }
            completion(Response(id: req.id, result: AnyCodable(["pong": true])))
        }
        handler.finalizeRegistration()

        let prevObserver = JSONLogger.shared._test_observer
        JSONLogger.shared._test_observer = { ev in
            if ev == "sock.auth.reject" {
                stateLock.withLock { sawRejectLog = true }
            }
        }
        defer { JSONLogger.shared._test_observer = prevObserver }

        let server = SocketServer(
            socketPath: path,
            sendTimeout: 0.5,
            peerAuthenticator: { _ in
                .getpeereidFailed(errno: EACCES, pid: getpid())
            }
        )
        server.messageHandler = handler
        try server.start()
        defer { server.stop() }

        let client = try connectClient(to: path)
        defer { close(client) }

        _ = sendAll(try encodeLine(Message(request: Request(id: "peereid-fail", method: "test.ping"))), to: client)

        assertPeerRejectedByClose(client, timeout: 1.0)
        XCTAssertTrue(waitUntil(timeout: 1.0) { stateLock.withLock { sawRejectLog } }, "must log sock.auth.reject")
        XCTAssertTrue(server.getClientSockets().isEmpty)
        XCTAssertFalse(stateLock.withLock { handlerInvoked })
    }

    func testPeerAuthRejectsNonPositivePidBeforeReadingBytes() throws {
        let path = makeTempSocketPath()
        let handler = MessageHandler()
        let stateLock = NSLock()
        var handlerInvoked = false
        var sawRejectLog = false

        handler.register(method: "test.ping") { req, completion in
            stateLock.withLock { handlerInvoked = true }
            completion(Response(id: req.id, result: AnyCodable(["pong": true])))
        }
        handler.finalizeRegistration()

        let prevObserver = JSONLogger.shared._test_observer
        JSONLogger.shared._test_observer = { ev in
            if ev == "sock.auth.reject" {
                stateLock.withLock { sawRejectLog = true }
            }
        }
        defer { JSONLogger.shared._test_observer = prevObserver }

        let server = SocketServer(
            socketPath: path,
            sendTimeout: 0.5,
            peerAuthenticator: { _ in
                .resolved(uid: geteuid(), gid: getegid(), pid: 0)
            }
        )
        server.messageHandler = handler
        try server.start()
        defer { server.stop() }

        let client = try connectClient(to: path)
        defer { close(client) }

        _ = sendAll(try encodeLine(Message(request: Request(id: "bad-pid", method: "test.ping"))), to: client)

        assertPeerRejectedByClose(client, timeout: 1.0)
        XCTAssertTrue(waitUntil(timeout: 1.0) { stateLock.withLock { sawRejectLog } }, "must log sock.auth.reject")
        XCTAssertTrue(server.getClientSockets().isEmpty)
        XCTAssertFalse(stateLock.withLock { handlerInvoked })
    }

    func testZeroByteUnauthorizedPeerClosesImmediatelyBeforeReadingAnyBytes() throws {
        let cases: [(String, SocketServer.PeerAuthenticator)] = [
            ("uid_mismatch", { _ in .resolved(uid: geteuid() &+ 99, gid: getegid(), pid: getpid()) }),
            ("getpeereid_failed", { _ in .getpeereidFailed(errno: EPERM, pid: getpid()) }),
            ("non_positive_pid", { _ in .resolved(uid: geteuid(), gid: getegid(), pid: 0) })
        ]

        for (label, authenticator) in cases {
            let path = makeTempSocketPath()
            let handler = MessageHandler()
            let stateLock = NSLock()
            var handlerInvoked = false
            var sawRejectLog = false

            handler.register(method: "test.ping") { req, completion in
                stateLock.withLock { handlerInvoked = true }
                completion(Response(id: req.id, result: AnyCodable(["pong": true])))
            }
            handler.finalizeRegistration()

            let prevObserver = JSONLogger.shared._test_observer
            JSONLogger.shared._test_observer = { ev in
                if ev == "sock.auth.reject" {
                    stateLock.withLock { sawRejectLog = true }
                }
            }
            defer { JSONLogger.shared._test_observer = prevObserver }

            let server = SocketServer(
                socketPath: path,
                sendTimeout: 0.5,
                peerAuthenticator: authenticator
            )
            server.messageHandler = handler
            try server.start()
            defer { server.stop() }

            // Connect and send ZERO bytes: server must reject & close immediately during accept
            // without waiting to read any bytes from the peer.
            let client = try connectClient(to: path)
            defer { close(client) }

            assertPeerRejectedByClose(client, timeout: 1.0)
            XCTAssertTrue(
                waitUntil(timeout: 1.0) { stateLock.withLock { sawRejectLog } },
                "\(label): zero-byte unauthorized peer must log sock.auth.reject"
            )
            XCTAssertTrue(
                server.getClientSockets().isEmpty,
                "\(label): zero-byte unauthorized peer must not be registered"
            )
            XCTAssertFalse(
                stateLock.withLock { handlerInvoked },
                "\(label): zero-byte unauthorized peer must produce zero handler invocations"
            )
        }
    }

    // MARK: - 2. Coordinate Rosetta Stone Translation (Retina 2x & Negative-Origin Displays)

    func testValidReceiptTranslatesRetina2xImageCoordinatesOnClickAndMove() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        let receipt = makeReceiptDict(
            geometryRevision: 5,
            displayUuid: "DISP-PRIMARY",
            spaceId: 42,
            sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 900.0],
            imagePx: ["width": 2880.0, "height": 1800.0],
            scale: 2.0
        )

        let clickResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "imageX": 200,
            "imageY": 500,
            "receipt": receipt
        ])
        XCTAssertNil(clickResp.error, "valid Retina 2x receipt click must succeed: \(String(describing: clickResp.error))")
        XCTAssertEqual(synth.actions.count, 1)
        XCTAssertEqual(synth.actions[0], .click(CGPoint(x: 100.0, y: 250.0), .left, 1))

        let moveResp = dispatchRPC(handler, method: "input.mouse.move", params: [
            "imageX": 2879,
            "imageY": 1799,
            "receipt": receipt
        ])
        XCTAssertNil(moveResp.error)
        XCTAssertEqual(synth.actions.count, 2)
        XCTAssertEqual(synth.actions[1], .move(CGPoint(x: 1439.5, y: 899.5)))
    }

    func testValidReceiptTranslatesNegativeOriginSecondaryDisplayImageCoordinates() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [
                makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42),
                makeNegativeSecondaryDisplay(uuid: "DISP-LEFT", spaceID: 77)
            ],
            revision: 9
        )
        // Also exercise displayUUID / spaceID wire-alias spellings and string spaceID.
        let receipt = makeReceiptDict(
            geometryRevision: 9,
            displayKey: "displayUUID",
            displayUuid: "DISP-LEFT",
            spaceKey: "spaceID",
            spaceId: "77",
            sourceRectPt: ["x": -1920.0, "y": -200.0, "width": 1920.0, "height": 1080.0],
            imagePx: ["width": 3840.0, "height": 2160.0],
            scale: 2.0
        )

        let resp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "imageX": 300,
            "imageY": 400,
            "receipt": receipt
        ])
        XCTAssertNil(resp.error, "negative-origin secondary display translation must succeed")
        XCTAssertEqual(synth.actions, [.click(CGPoint(x: -1770.0, y: 0.0), .left, 1)])

        // Drag with image coordinates on negative-origin display.
        let dragResp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromImageX": 0,
            "fromImageY": 0,
            "toImageX": 1920,
            "toImageY": 1080,
            "receipt": receipt
        ])
        XCTAssertNil(dragResp.error)
        XCTAssertEqual(synth.actions.last, .drag(CGPoint(x: -1920.0, y: -200.0), CGPoint(x: -960.0, y: 340.0), .left, 12))
    }

    // MARK: - 3. Stale Receipt Rejections (-32003 / ERR_STALE_RECEIPT)

    func testStaleGeometryRevisionFailsClosedWith32003() {
        let (handler, synth, _, notifier) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        // Advance revision to 6 so receipt(5) is stale.
        notifier.notifyGeometryChanged(reason: "layout.apply")

        let staleReceipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        let resp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 100,
            "y": 100,
            "receipt": staleReceipt
        ])
        XCTAssertEqual(resp.error?.code, -32003)
        XCTAssertTrue(synth.actions.isEmpty, "stale receipt must fail closed before synthesizing any input")

        // Also check keyboard RPCs fail closed on stale receipt.
        let typeResp = dispatchRPC(handler, method: "input.key.type", params: [
            "text": "hello",
            "receipt": staleReceipt
        ])
        XCTAssertEqual(typeResp.error?.code, -32003)

        let pressResp = dispatchRPC(handler, method: "input.key.press", params: [
            "key": "enter",
            "receipt": staleReceipt
        ])
        XCTAssertEqual(pressResp.error?.code, -32003)
        XCTAssertTrue(synth.actions.isEmpty)
    }

    func testActiveSpaceIdMismatchFailsClosedWith32003() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 99)],
            revision: 5
        )
        let receipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)

        let resp = dispatchRPC(handler, method: "input.mouse.move", params: [
            "x": 200,
            "y": 200,
            "receipt": receipt
        ])
        XCTAssertEqual(resp.error?.code, -32003)
        XCTAssertTrue(synth.actions.isEmpty)
    }

    func testMissingDisplayUuidFailsClosedWith32003() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        let receipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-GONE", spaceId: 42)

        let resp = dispatchRPC(handler, method: "input.mouse.scroll", params: [
            "x": 200,
            "y": 200,
            "dy": -10,
            "receipt": receipt
        ])
        XCTAssertEqual(resp.error?.code, -32003)
        XCTAssertTrue(synth.actions.isEmpty)
    }

    func testQueuedReceiptFailsClosedWhenGeometryRevisionAdvancesWhileBlockedOnSynthesisQueue() {
        let (handler, synth, stateProvider, notifier) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        let receipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)

        let blockerEntered = expectation(description: "blocker running on synthesis queue")
        let releaseBlocker = DispatchSemaphore(value: 0)
        synth.queue.async {
            blockerEntered.fulfill()
            releaseBlocker.wait()
        }
        wait(for: [blockerEntered], timeout: 2.0)

        // Call #1 to stateProvider.getState() is pre-dispatch validation; reaching Call #2 proves
        // pre-dispatch freshness PASSED and the only remaining check is inside synth.queue.
        let passedPreDispatch = expectation(description: "RPC passed pre-dispatch freshness check")
        stateProvider.onGetState = { callCount in
            if callCount == 2 {
                passedPreDispatch.fulfill()
            }
        }

        let rpcDone = expectation(description: "queued RPC completed")
        var captured: Response?
        let request = Request(
            id: "queued-rev-stale",
            method: "input.mouse.click",
            params: [
                "x": AnyCodable(100),
                "y": AnyCodable(100),
                "receipt": AnyCodable(receipt)
            ]
        )
        handler.handle(request: request) { response in
            captured = response
            rpcDone.fulfill()
        }

        wait(for: [passedPreDispatch], timeout: 2.0)
        // Advance geometryRevision while the RPC is blocked behind the earlier synthesis op.
        notifier.notifyGeometryChanged(reason: "queued.geometry.drift")
        releaseBlocker.signal()

        wait(for: [rpcDone], timeout: 2.0)
        XCTAssertEqual(captured?.error?.code, -32003, "queued RPC must fail closed with ERR_STALE_RECEIPT at execution boundary")
        XCTAssertTrue(synth.actions.isEmpty, "stale queued RPC must synthesize ZERO input")
    }

    func testQueuedReceiptFailsClosedWhenActiveSpaceChangesWhileBlockedOnSynthesisQueue() {
        let (handler, synth, stateProvider, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        let receipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)

        let blockerEntered = expectation(description: "blocker running on synthesis queue")
        let releaseBlocker = DispatchSemaphore(value: 0)
        synth.queue.async {
            blockerEntered.fulfill()
            releaseBlocker.wait()
        }
        wait(for: [blockerEntered], timeout: 2.0)

        let passedPreDispatch = expectation(description: "RPC passed pre-dispatch freshness check")
        stateProvider.onGetState = { callCount in
            if callCount == 2 {
                passedPreDispatch.fulfill()
            }
        }

        let rpcDone = expectation(description: "queued RPC completed")
        var captured: Response?
        let request = Request(
            id: "queued-space-stale",
            method: "input.mouse.move",
            params: [
                "x": AnyCodable(150),
                "y": AnyCodable(200),
                "receipt": AnyCodable(receipt)
            ]
        )
        handler.handle(request: request) { response in
            captured = response
            rpcDone.fulfill()
        }

        wait(for: [passedPreDispatch], timeout: 2.0)
        // Switch activeSpaceID while geometryRevision stays at 5 and synth.queue is still blocked.
        stateProvider.setState(makeState(displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 88)]))
        releaseBlocker.signal()

        wait(for: [rpcDone], timeout: 2.0)
        XCTAssertEqual(captured?.error?.code, -32003, "queued RPC must fail closed when activeSpaceID changes before synthesis")
        XCTAssertTrue(synth.actions.isEmpty, "stale queued RPC must synthesize ZERO input")
    }

    func testStateManagerPublishesSynchronousFreshnessSnapshot() async {
        let previous = await StateManager.shared.getState()
        let expectedFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let testState = makeState(displays: [makePrimaryDisplay(uuid: "DISP-SYNC-TEST", spaceID: 555)])
        await StateManager.shared._test_setState(testState)

        // Synchronous nonisolated read safe from InputSynthesizer.queue.
        let snapshot = StateManager.shared.currentFreshnessSnapshot()

        // Restore synchronously before asserting/returning (never an un-awaited Task in defer).
        await StateManager.shared._test_setState(previous)

        XCTAssertEqual(snapshot.activeSpaceByDisplay["DISP-SYNC-TEST"], .some(555))
        XCTAssertEqual(snapshot.displays["DISP-SYNC-TEST"]?.frame, expectedFrame)
        XCTAssertEqual(snapshot.displays["DISP-SYNC-TEST"]?.backingScaleFactor, 2.0)
    }

    func testDisplayResolutionAndScaleChangeWithoutRevisionBumpFailsClosedWith32003() {
        // 1. Pre-dispatch resolution shrink during the 300ms reconcile window (geometryRevision stays 5).
        let (handler, synth, stateProvider, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        let receipt = makeReceiptDict(
            geometryRevision: 5,
            displayUuid: "DISP-PRIMARY",
            spaceId: 42,
            sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 900.0],
            imagePx: ["width": 2880.0, "height": 1800.0],
            scale: 2.0
        )

        var shrunkDisplay = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        shrunkDisplay.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        stateProvider.setState(makeState(displays: [shrunkDisplay]))

        let shrunkResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "imageX": 200,
            "imageY": 200,
            "receipt": receipt
        ])
        XCTAssertEqual(shrunkResp.error?.code, -32003, "resolution shrink before revision bump must fail closed with ERR_STALE_RECEIPT")
        XCTAssertTrue(synth.actions.isEmpty)

        // 2. Pre-dispatch display origin shift during the 300ms reconcile window (geometryRevision stays 5).
        var shiftedDisplay = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        shiftedDisplay.frame = CGRect(x: 200, y: 0, width: 1440, height: 900)
        stateProvider.setState(makeState(displays: [shiftedDisplay]))

        let shiftedResp = dispatchRPC(handler, method: "input.mouse.move", params: [
            "x": 300,
            "y": 300,
            "receipt": receipt
        ])
        XCTAssertEqual(shiftedResp.error?.code, -32003, "display origin shift before revision bump must fail closed with ERR_STALE_RECEIPT")
        XCTAssertTrue(synth.actions.isEmpty)

        // 3. Pre-dispatch backingScaleFactor change (2.0 -> 1.0) while geometryRevision stays 5.
        var rescaledDisplay = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        rescaledDisplay.backingScaleFactor = 1.0
        stateProvider.setState(makeState(displays: [rescaledDisplay]))

        let rescaledResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 100,
            "y": 100,
            "receipt": receipt
        ])
        XCTAssertEqual(rescaledResp.error?.code, -32003, "backingScaleFactor change before revision bump must fail closed with ERR_STALE_RECEIPT")
        XCTAssertTrue(synth.actions.isEmpty)
    }

    func testQueuedReceiptFailsClosedWhenDisplayScaleChangesWhileBlockedOnSynthesisQueue() {
        let (handler, synth, stateProvider, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        let receipt = makeReceiptDict(
            geometryRevision: 5,
            displayUuid: "DISP-PRIMARY",
            spaceId: 42,
            sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 900.0],
            imagePx: ["width": 2880.0, "height": 1800.0],
            scale: 2.0
        )

        let blockerEntered = expectation(description: "blocker running on synthesis queue")
        let releaseBlocker = DispatchSemaphore(value: 0)
        synth.queue.async {
            blockerEntered.fulfill()
            releaseBlocker.wait()
        }
        wait(for: [blockerEntered], timeout: 2.0)

        let passedPreDispatch = expectation(description: "RPC passed pre-dispatch freshness check")
        stateProvider.onGetState = { callCount in
            if callCount == 2 {
                passedPreDispatch.fulfill()
            }
        }

        let rpcDone = expectation(description: "queued RPC completed")
        var captured: Response?
        let request = Request(
            id: "queued-scale-stale",
            method: "input.mouse.click",
            params: [
                "imageX": AnyCodable(200),
                "imageY": AnyCodable(200),
                "receipt": AnyCodable(receipt)
            ]
        )
        handler.handle(request: request) { response in
            captured = response
            rpcDone.fulfill()
        }

        wait(for: [passedPreDispatch], timeout: 2.0)
        // Simulate a backingScaleFactor change while queued behind another op and BEFORE
        // GridReconciler's 300ms delay bumps geometryRevision.
        var rescaled = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        rescaled.backingScaleFactor = 1.0
        stateProvider.setState(makeState(displays: [rescaled]))
        releaseBlocker.signal()

        wait(for: [rpcDone], timeout: 2.0)
        XCTAssertEqual(captured?.error?.code, -32003, "queued RPC must fail closed at execution boundary on display scale change")
        XCTAssertTrue(synth.actions.isEmpty, "stale queued RPC must synthesize ZERO input")
    }

    func testStateManagerDisplayApplyImmediatelyBumpsGeometryRevision() async {
        let previousState = await StateManager.shared.getState()
        let notifier = GridGeometryNotifier()
        notifier.notifyGeometryChanged(reason: "test.init")
        let initialRev = notifier.currentRevision

        await StateManager.shared.setGeometryNotifier(notifier)
        await StateManager.shared._test_setState(
            makeState(displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)])
        )

        // Simulate display resolution growth (which would still contain old sourceRectPt)
        // during StateManager's display reconfiguration refresh: revision must bump immediately
        // without waiting for GridReconciler's 300ms debounce.
        var grown = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        grown.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        await StateManager.shared._test_applyDisplays([grown])
        let revAfterGrow = notifier.currentRevision
        let snapAfterGrow = StateManager.shared.currentFreshnessSnapshot()

        // Simulate scale-only change (same frame, 2.0 -> 1.0): revision must also bump immediately.
        var rescaled = grown
        rescaled.backingScaleFactor = 1.0
        await StateManager.shared._test_applyDisplays([rescaled])
        let revAfterScale = notifier.currentRevision
        let snapAfterScale = StateManager.shared.currentFreshnessSnapshot()

        // Restore shared singleton state synchronously before asserting/returning.
        await StateManager.shared.setGeometryNotifier(nil)
        await StateManager.shared._test_setState(previousState)

        XCTAssertGreaterThan(revAfterGrow, initialRev, "display bounds change must immediately bump geometryRevision")
        XCTAssertEqual(snapAfterGrow.displays["DISP-PRIMARY"]?.frame, CGRect(x: 0, y: 0, width: 1920, height: 1080))
        XCTAssertGreaterThan(revAfterScale, revAfterGrow, "display scale change must immediately bump geometryRevision")
        XCTAssertEqual(snapAfterScale.displays["DISP-PRIMARY"]?.backingScaleFactor, 1.0)
    }

    func testProductionScrollCGEventCarriesValidatedTargetLocation() throws {
        let capturedLock = NSLock()
        var postedEvents: [(CGEventType, CGPoint, Int64, Int64)] = []

        let prodSynth = InputSynthesizer(
            eventPoster: { ev, _ in
                capturedLock.withLock {
                    postedEvents.append((
                        ev.type,
                        ev.location,
                        ev.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
                        ev.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
                    ))
                }
            },
            sleepFn: { _ in }
        )

        // 1. Direct production scroll event builder sets event.location == validatedTarget.
        let primaryTarget = CGPoint(x: 345.5, y: 678.25)
        let directEvent = try prodSynth.makeScrollEvent(at: primaryTarget, dx: 4, dy: -12, flags: [.maskCommand])
        XCTAssertEqual(directEvent.type, .scrollWheel)
        XCTAssertEqual(directEvent.location.x, primaryTarget.x, accuracy: 0.001)
        XCTAssertEqual(directEvent.location.y, primaryTarget.y, accuracy: 0.001)
        XCTAssertTrue(directEvent.flags.contains(.maskCommand))

        // 2. End-to-end receipt-bearing input.mouse.scroll through MessageHandler -> production InputSynthesizer
        // on a negative-origin secondary display verifies the posted scroll CGEvent pins event.location
        // to the translated validated target (immune to cursor drift during move-to-scroll settle).
        let handler = MessageHandler()
        let stateProvider = FakeReceiptStateProvider(state: makeState(displays: [
            makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42),
            makeNegativeSecondaryDisplay(uuid: "DISP-LEFT", spaceID: 77)
        ]))
        let notifier = GridGeometryNotifier()
        notifier.notifyGeometryChanged(reason: "test.scroll")
        handler.inputSynthesizer = prodSynth
        handler.inputStateProvider = stateProvider
        handler.geometryNotifier = notifier
        handler.finalizeRegistration()

        let receipt = makeReceiptDict(
            geometryRevision: 1,
            displayUuid: "DISP-LEFT",
            spaceId: 77,
            sourceRectPt: ["x": -1920.0, "y": -200.0, "width": 1920.0, "height": 1080.0],
            imagePx: ["width": 3840.0, "height": 2160.0],
            scale: 2.0
        )

        let resp = dispatchRPC(handler, method: "input.mouse.scroll", params: [
            "imageX": 300,   // -> global x = -1770.0
            "imageY": 400,   // -> global y = 0.0
            "dx": 3,
            "dy": -15,
            "receipt": receipt
        ])
        XCTAssertNil(resp.error, "valid receipt scroll must succeed: \(String(describing: resp.error))")

        let validatedTarget = CGPoint(x: -1770.0, y: 0.0)
        let scrollEvents = capturedLock.withLock { postedEvents.filter { $0.0 == .scrollWheel } }
        XCTAssertEqual(scrollEvents.count, 1, "expected exactly one production scroll CGEvent")
        if let scroll = scrollEvents.first {
            XCTAssertEqual(scroll.1.x, validatedTarget.x, accuracy: 0.001, "scroll CGEvent.location.x must equal validatedTarget.x")
            XCTAssertEqual(scroll.1.y, validatedTarget.y, accuracy: 0.001, "scroll CGEvent.location.y must equal validatedTarget.y")
            XCTAssertEqual(scroll.2, -15)
            XCTAssertEqual(scroll.3, 3)
        }
    }

    // MARK: - 4. Malformed / Non-Finite Receipt & Out-of-Bounds Coordinates (-32602)

    func testMalformedAndNonFiniteReceiptsFailClosedWith32602() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )

        let badReceipts: [(String, Any)] = [
            ("non-object", "not-a-receipt"),
            ("zero spaceId", makeReceiptDict(geometryRevision: 5, spaceId: 0)),
            ("zero string spaceId", makeReceiptDict(geometryRevision: 5, spaceId: "0")),
            ("NaN sourceRectPt.x", makeReceiptDict(
                geometryRevision: 5,
                sourceRectPt: ["x": Double.nan, "y": 0.0, "width": 1440.0, "height": 900.0]
            )),
            ("Inf sourceRectPt.width", makeReceiptDict(
                geometryRevision: 5,
                sourceRectPt: ["x": 0.0, "y": 0.0, "width": Double.infinity, "height": 900.0]
            )),
            ("zero sourceRectPt.height", makeReceiptDict(
                geometryRevision: 5,
                sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 0.0]
            )),
            ("negative imagePx.width", makeReceiptDict(
                geometryRevision: 5,
                imagePx: ["width": -2880.0, "height": 1800.0]
            )),
            ("invalid redaction rect width=0", makeReceiptDict(
                geometryRevision: 5,
                redactions: [["rectPt": ["x": 10.0, "y": 10.0, "width": 0.0, "height": 50.0], "tier": "hard", "reason": "pw"]]
            )),
            ("non-finite redaction rect", makeReceiptDict(
                geometryRevision: 5,
                redactions: [["rectPt": ["x": 10.0, "y": Double.nan, "width": 50.0, "height": 50.0], "tier": "hard"]]
            ))
        ]

        for (label, badReceipt) in badReceipts {
            let resp = dispatchRPC(handler, method: "input.mouse.click", params: [
                "x": 100,
                "y": 100,
                "receipt": badReceipt
            ])
            XCTAssertEqual(resp.error?.code, -32602, "case '\(label)' must fail closed with -32602")
        }
        XCTAssertTrue(synth.actions.isEmpty)
    }

    func testExplicitNullReceiptFailsClosedWith32602() throws {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )

        // In-memory NSNull receipt must be rejected with -32602, never treated as legacy unguarded call.
        let nsNullResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 100,
            "y": 100,
            "receipt": NSNull()
        ])
        XCTAssertEqual(nsNullResp.error?.code, -32602, "NSNull receipt must fail closed with -32602")

        // Swift Optional<Any>.none wrapped in AnyCodable (what JSONDecoder produces for null).
        let nilAnyResp = dispatchRPC(handler, method: "input.mouse.move", params: [
            "x": 100,
            "y": 100,
            "receipt": Optional<Any>.none as Any
        ])
        XCTAssertEqual(nilAnyResp.error?.code, -32602, "Optional.none receipt must fail closed with -32602")

        // Real JSON wire payload with explicit `"receipt": null`.
        for (method, extraFields) in [
            ("input.mouse.click", "\"x\": 100, \"y\": 100,"),
            ("input.key.type", "\"text\": \"hello\",")
        ] {
            let wireJSON = """
            {
              "type": "request",
              "request": {
                "id": "null-receipt-\(method)",
                "method": "\(method)",
                "params": {
                  \(extraFields)
                  "receipt": null
                }
              }
            }
            """
            let decoded = try decodeMessage(Data(wireJSON.utf8))
            guard let req = decoded.request else {
                XCTFail("expected decoded request for \(method)")
                return
            }
            let exp = expectation(description: "wire null receipt \(method)")
            var response: Response?
            handler.handle(request: req) { resp in
                response = resp
                exp.fulfill()
            }
            wait(for: [exp], timeout: 2.0)
            XCTAssertEqual(response?.error?.code, -32602, "JSON null receipt on \(method) must fail closed with -32602")
        }

        XCTAssertTrue(synth.actions.isEmpty, "null receipt must synthesize ZERO input")
    }

    func testExplicitNullOrNonArrayRedactionsFailClosedWith32602() throws {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )

        // 1. Omitted `redactions` key defaults to [] and succeeds.
        var omittedReceipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        omittedReceipt.removeValue(forKey: "redactions")
        let okResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 100,
            "y": 100,
            "receipt": omittedReceipt
        ])
        XCTAssertNil(okResp.error, "receipt with omitted redactions key must default to [] and succeed")
        XCTAssertEqual(synth.actions.count, 1)

        // 2. Explicit NSNull / Optional.none / non-array values MUST fail closed with -32602.
        let invalidRedactionsValues: [(String, Any)] = [
            ("NSNull", NSNull()),
            ("Optional.none", Optional<Any>.none as Any),
            ("string", "none"),
            ("object", ["rectPt": ["x": 0.0, "y": 0.0, "width": 10.0, "height": 10.0]]),
            ("number", 123),
            ("bool", false)
        ]

        for (label, badVal) in invalidRedactionsValues {
            var badReceipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
            badReceipt["redactions"] = badVal
            let resp = dispatchRPC(handler, method: "input.mouse.click", params: [
                "x": 100,
                "y": 100,
                "receipt": badReceipt
            ])
            XCTAssertEqual(resp.error?.code, -32602, "redactions=\(label) must fail closed with -32602")
        }

        // 3. Real JSON wire payloads with `"redactions": null` and non-array `"redactions": {}`.
        for (label, redactionsLiteral) in [("null", "null"), ("object", "{}"), ("string", "\"none\"")] {
            let wireJSON = """
            {
              "type": "request",
              "request": {
                "id": "bad-redactions-\(label)",
                "method": "input.mouse.click",
                "params": {
                  "x": 100,
                  "y": 100,
                  "receipt": {
                    "receiptId": "rcpt-bad-redactions",
                    "geometryRevision": 5,
                    "displayUuid": "DISP-PRIMARY",
                    "spaceId": 42,
                    "sourceRectPt": {"x": 0, "y": 0, "width": 1440, "height": 900},
                    "imagePx": {"width": 2880, "height": 1800},
                    "scale": 2.0,
                    "ptsNs": 123456789000,
                    "redactions": \(redactionsLiteral)
                  }
                }
              }
            }
            """
            let decoded = try decodeMessage(Data(wireJSON.utf8))
            guard let req = decoded.request else {
                XCTFail("expected decoded request for redactions=\(label)")
                return
            }
            let exp = expectation(description: "wire redactions \(label)")
            var response: Response?
            handler.handle(request: req) { resp in
                response = resp
                exp.fulfill()
            }
            wait(for: [exp], timeout: 2.0)
            XCTAssertEqual(response?.error?.code, -32602, "JSON wire redactions=\(label) must fail closed with -32602")
        }

        XCTAssertEqual(synth.actions.count, 1, "rejected redactions payloads must synthesize ZERO additional input")
    }

    func testOutOfBoundsAndNonFiniteImageCoordinatesFailClosedWith32602() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        let receipt = makeReceiptDict(
            geometryRevision: 5,
            sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 900.0],
            imagePx: ["width": 2880.0, "height": 1800.0]
        )

        let badCoords: [(String, Double, Double)] = [
            ("imageX == width", 2880.0, 100.0),
            ("imageY == height", 100.0, 1800.0),
            ("imageX < 0", -0.1, 100.0),
            ("imageY < 0", 100.0, -1.0),
            ("imageX NaN", Double.nan, 100.0),
            ("imageY Infinity", 100.0, Double.infinity)
        ]

        for (label, ix, iy) in badCoords {
            let resp = dispatchRPC(handler, method: "input.mouse.click", params: [
                "imageX": ix,
                "imageY": iy,
                "receipt": receipt
            ])
            XCTAssertEqual(resp.error?.code, -32602, "case '\(label)' must reject with -32602")
        }

        // imageX/imageY without receipt must fail closed with -32602.
        let noReceiptResp = dispatchRPC(handler, method: "input.mouse.move", params: [
            "imageX": 100,
            "imageY": 100
        ])
        XCTAssertEqual(noReceiptResp.error?.code, -32602)
        XCTAssertTrue(synth.actions.isEmpty)
    }

    // MARK: - 5. Redacted Target Rejections (-32002 / ERR_REDACTED_TARGET)

    func testPointInsideRedactionRectFailsClosedWith32002() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        let receipt = makeReceiptDict(
            geometryRevision: 5,
            sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 900.0],
            imagePx: ["width": 2880.0, "height": 1800.0],
            redactions: [
                [
                    "rectPt": ["x": 100.0, "y": 100.0, "width": 200.0, "height": 150.0],
                    "tier": "strict",
                    "reason": "password_field"
                ]
            ]
        )

        // Global point inside redaction rect.
        let globalResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 150,
            "y": 175,
            "receipt": receipt
        ])
        XCTAssertEqual(globalResp.error?.code, -32002)

        // Translated imageX/imageY landing inside redaction rect: (300/2, 350/2) = (150, 175).
        let imageResp = dispatchRPC(handler, method: "input.mouse.move", params: [
            "imageX": 300,
            "imageY": 350,
            "receipt": receipt
        ])
        XCTAssertEqual(imageResp.error?.code, -32002)

        // Click with omitted x/y while current cursor sits inside redaction rect.
        synth.currentPosition = CGPoint(x: 200, y: 200)
        let cursorResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "receipt": receipt
        ])
        XCTAssertEqual(cursorResp.error?.code, -32002)

        // Scroll inside redaction rect.
        let scrollResp = dispatchRPC(handler, method: "input.mouse.scroll", params: [
            "x": 100,
            "y": 100,
            "dy": -5,
            "receipt": receipt
        ])
        XCTAssertEqual(scrollResp.error?.code, -32002)

        XCTAssertTrue(synth.actions.isEmpty, "redacted targets must never synthesize any input")
    }

    func testDragCrossingOrTouchingRedactionRectFailsClosedWith32002() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        let receipt = makeReceiptDict(
            geometryRevision: 5,
            sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 900.0],
            imagePx: ["width": 2880.0, "height": 1800.0],
            redactions: [
                [
                    "rectPt": ["x": 200.0, "y": 200.0, "width": 100.0, "height": 100.0],
                    "tier": "hard",
                    "reason": "secret_overlay"
                ]
            ]
        )

        // Neither endpoint is inside [200,300]x[200,300], but diagonal crosses straight through it.
        let crossResp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 100,
            "fromY": 100,
            "toX": 400,
            "toY": 400,
            "receipt": receipt
        ])
        XCTAssertEqual(crossResp.error?.code, -32002)

        // Horizontal drag via image coordinates crossing the redaction rect.
        let imageCrossResp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromImageX": 200,  // global x = 100
            "fromImageY": 500,  // global y = 250
            "toImageX": 800,    // global x = 400
            "toImageY": 500,    // global y = 250
            "receipt": receipt
        ])
        XCTAssertEqual(imageCrossResp.error?.code, -32002)
        XCTAssertTrue(synth.actions.isEmpty)

        // Drag whose bounding box overlaps the redaction rect, but the actual segment misses it, MUST succeed.
        // Segment (0, 280) -> (220, 500): at x = 200, y = 480 > 300 (clean miss).
        let missResp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 0,
            "fromY": 280,
            "toX": 220,
            "toY": 500,
            "receipt": receipt
        ])
        XCTAssertNil(missResp.error, "non-intersecting drag must succeed")
        XCTAssertEqual(synth.actions, [.drag(CGPoint(x: 0, y: 280), CGPoint(x: 220, y: 500), .left, 12)])

        // Drag with `from` endpoint inside redaction rect fails closed.
        let fromInsideResp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 250,
            "fromY": 250,
            "toX": 500,
            "toY": 500,
            "receipt": receipt
        ])
        XCTAssertEqual(fromInsideResp.error?.code, -32002)

        // Drag with `to` endpoint inside redaction rect fails closed.
        let toInsideResp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 50,
            "fromY": 50,
            "toX": 250,
            "toY": 250,
            "receipt": receipt
        ])
        XCTAssertEqual(toInsideResp.error?.code, -32002)
        XCTAssertEqual(synth.actions.count, 1, "only the non-intersecting drag may have been synthesized")
    }

    func testDragTouchingRedactionCornerFailsClosedWithoutReciprocalRoundingSlip() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        // Exact regression case where `1.0 / 98.0` reciprocal slab rounding slipped past corner (49, 150):
        // Segment (0, 100) -> (98, 200) hits exact corner (49, 150) of rect (30, 150, width: 19, height: 10).
        let cornerRect = CGRect(x: 30, y: 150, width: 19, height: 10)
        let receipt = makeReceiptDict(
            geometryRevision: 5,
            sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 900.0],
            imagePx: ["width": 2880.0, "height": 1800.0],
            redactions: [
                [
                    "rectPt": ["x": 30.0, "y": 150.0, "width": 19.0, "height": 10.0],
                    "tier": "hard",
                    "reason": "corner_secret"
                ]
            ]
        )

        let dragResp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 0,
            "fromY": 100,
            "toX": 98,
            "toY": 200,
            "receipt": receipt
        ])
        XCTAssertEqual(dragResp.error?.code, -32002, "corner-touching drag MUST be rejected with ERR_REDACTED_TARGET")
        XCTAssertTrue(synth.actions.isEmpty, "corner-touching drag must synthesize ZERO input")

        // Verify reversed direction, negative-origin shifted coordinates, and sub-pixel boundaries directly.
        XCTAssertTrue(ObserveReceiptGuard.segment(from: CGPoint(x: 0, y: 100), to: CGPoint(x: 98, y: 200), intersects: cornerRect))
        XCTAssertTrue(ObserveReceiptGuard.segment(from: CGPoint(x: 98, y: 200), to: CGPoint(x: 0, y: 100), intersects: cornerRect))
        XCTAssertTrue(ObserveReceiptGuard.segment(
            from: CGPoint(x: -1920, y: -100),
            to: CGPoint(x: -1822, y: 0),
            intersects: CGRect(x: -1890, y: -50, width: 19, height: 10)
        ))
        XCTAssertTrue(ObserveReceiptGuard.segment(
            from: CGPoint(x: 0, y: 100),
            to: CGPoint(x: 98, y: 200),
            intersects: CGRect(x: 30, y: 149.999999, width: 19, height: 10)
        ))
        XCTAssertFalse(ObserveReceiptGuard.segment(
            from: CGPoint(x: 0, y: 100),
            to: CGPoint(x: 98, y: 200),
            intersects: CGRect(x: 30, y: 150.000001, width: 19, height: 10)
        ))
    }

    func testValidReceiptAllowsKeyboardAndJsonWireDecodedRequests() throws {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 7
        )
        let receipt = makeReceiptDict(geometryRevision: 7, displayUuid: "DISP-PRIMARY", spaceId: 42)

        let typeResp = dispatchRPC(handler, method: "input.key.type", params: [
            "text": "ok",
            "receipt": receipt
        ])
        XCTAssertNil(typeResp.error)

        let pressResp = dispatchRPC(handler, method: "input.key.press", params: [
            "key": "cmd+s",
            "receipt": receipt
        ])
        XCTAssertNil(pressResp.error)
        XCTAssertEqual(synth.actions.count, 2)

        // Exercise real JSON wire decoding through Message -> Request -> AnyCodable -> MessageHandler.
        let wireJSON = """
        {
          "type": "request",
          "request": {
            "id": "wire-1",
            "method": "input.mouse.click",
            "params": {
              "imageX": 400,
              "imageY": 600,
              "receipt": {
                "receiptId": "rcpt-wire-1",
                "geometryRevision": 7,
                "policyRevision": 1,
                "displayUuid": "DISP-PRIMARY",
                "spaceId": 42,
                "sourceRectPt": {"x": 0, "y": 0, "width": 1440, "height": 900},
                "imagePx": {"width": 2880, "height": 1800},
                "scale": 2.0,
                "redactions": [
                  {"rectPt": {"x": 800, "y": 600, "width": 100, "height": 50}, "tier": "hard", "reason": "token"}
                ],
                "staleAfterMs": 3000,
                "ptsNs": 987654321000
              }
            }
          }
        }
        """
        let decoded = try decodeMessage(Data(wireJSON.utf8))
        guard let wireRequest = decoded.request else {
            XCTFail("expected decoded request")
            return
        }
        let exp = expectation(description: "wire rpc")
        var wireResponse: Response?
        handler.handle(request: wireRequest) { resp in
            wireResponse = resp
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)
        XCTAssertNil(wireResponse?.error)
        XCTAssertEqual(synth.actions.last, .click(CGPoint(x: 200.0, y: 300.0), .left, 1))
    }

    // MARK: - 6. Backwards Compatibility Without Receipt

    func testInputCallsWithoutReceiptRemainBackwardsCompatible() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 0
        )
        // Even with no geometryNotifier wired, human/CLI calls without receipt must keep working.
        handler.geometryNotifier = nil

        XCTAssertNil(dispatchRPC(handler, method: "input.mouse.move", params: ["x": 50, "y": 60]).error)
        XCTAssertNil(dispatchRPC(handler, method: "input.mouse.click", params: ["x": 50, "y": 60]).error)
        XCTAssertNil(dispatchRPC(handler, method: "input.mouse.drag", params: ["fromX": 10, "fromY": 20, "toX": 30, "toY": 40]).error)
        XCTAssertNil(dispatchRPC(handler, method: "input.mouse.scroll", params: ["x": 50, "y": 60, "dy": -3]).error)
        XCTAssertNil(dispatchRPC(handler, method: "input.key.type", params: ["text": "abc"]).error)
        XCTAssertNil(dispatchRPC(handler, method: "input.key.press", params: ["key": "enter"]).error)

        XCTAssertEqual(synth.actions.count, 6)
    }

    func testLegacyReceiptFreePartialCoordinatesResolveToCursorFallback() {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        synth.currentPosition = CGPoint(x: 321, y: 456)

        // Receipt-free click with only x supplied -> falls back to current cursor (point == nil).
        let clickXOnly = dispatchRPC(handler, method: "input.mouse.click", params: ["x": 100])
        XCTAssertNil(clickXOnly.error, "legacy receipt-free click with only x must fall back to cursor")
        XCTAssertEqual(synth.actions.last, .click(nil, .left, 1))

        // Receipt-free scroll with only x supplied -> falls back to current cursor (point == nil).
        let scrollXOnly = dispatchRPC(handler, method: "input.mouse.scroll", params: ["x": 100, "dy": -5])
        XCTAssertNil(scrollXOnly.error, "legacy receipt-free scroll with only x must fall back to cursor")
        XCTAssertEqual(synth.actions.last, .scroll(nil, 0, -5))

        // Receipt-free scroll with only y supplied -> falls back to current cursor (point == nil).
        let scrollYOnly = dispatchRPC(handler, method: "input.mouse.scroll", params: ["y": 200, "dy": 4])
        XCTAssertNil(scrollYOnly.error, "legacy receipt-free scroll with only y must fall back to cursor")
        XCTAssertEqual(synth.actions.last, .scroll(nil, 0, 4))

        // Receipt-bearing click and scroll with only x supplied MUST still fail closed with -32602.
        let receipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        let guardedClickXOnly = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 100,
            "receipt": receipt
        ])
        XCTAssertEqual(guardedClickXOnly.error?.code, -32602, "receipt-bearing click with partial coordinates must still fail closed")

        let guardedScrollXOnly = dispatchRPC(handler, method: "input.mouse.scroll", params: [
            "x": 100,
            "dy": -5,
            "receipt": receipt
        ])
        XCTAssertEqual(guardedScrollXOnly.error?.code, -32602, "receipt-bearing scroll with partial coordinates must still fail closed")
        XCTAssertEqual(synth.actions.count, 3, "rejected receipt-bearing partial coordinate calls must synthesize ZERO input")
    }

    func testReceiptBackedTargetsOutsideSourceRectPtAreRejectedAcrossDisplays() {
        let displayA = makePrimaryDisplay(uuid: "DISP-A", spaceID: 42)
        let displayB = DisplayState(
            uuid: "DISP-B",
            currentSpaceID: 99,
            spaces: [99],
            displayID: 3,
            name: "External Right",
            frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
            backingScaleFactor: 2.0,
            isMain: false
        )
        let displayLeft = makeNegativeSecondaryDisplay(uuid: "DISP-LEFT", spaceID: 77)

        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [displayA, displayB, displayLeft],
            revision: 5
        )

        // Fresh, valid receipt strictly covering display A: [0, 1440) x [0, 900).
        let receiptA = makeReceiptDict(
            geometryRevision: 5,
            displayUuid: "DISP-A",
            spaceId: 42,
            sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1440.0, "height": 900.0],
            imagePx: ["width": 2880.0, "height": 1800.0],
            scale: 2.0
        )

        // 1. Explicit global click onto display B must fail closed.
        let clickOnB = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 1600,
            "y": 300,
            "receipt": receiptA
        ])
        XCTAssertEqual(clickOnB.error?.code, -32602, "click on display B with display A receipt must fail closed")

        // 2. Click on the exact shared border x == 1440 (first pixel of display B) must fail closed.
        let clickOnBorder = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 1440,
            "y": 300,
            "receipt": receiptA
        ])
        XCTAssertEqual(clickOnBorder.error?.code, -32602, "click on right boundary x==maxX belonging to display B must fail closed")

        // 3. Explicit move onto negative-origin left display must fail closed.
        let moveOnLeft = dispatchRPC(handler, method: "input.mouse.move", params: [
            "x": -500,
            "y": 100,
            "receipt": receiptA
        ])
        XCTAssertEqual(moveOnLeft.error?.code, -32602, "move on left display with display A receipt must fail closed")

        // 4. Omitted x/y click & scroll while current cursor sits on display B must fail closed.
        synth.currentPosition = CGPoint(x: 1600, y: 300)
        let cursorClickOnB = dispatchRPC(handler, method: "input.mouse.click", params: [
            "receipt": receiptA
        ])
        XCTAssertEqual(cursorClickOnB.error?.code, -32602, "pinned cursor click on display B must fail closed")

        let cursorScrollOnB = dispatchRPC(handler, method: "input.mouse.scroll", params: [
            "dy": -10,
            "receipt": receiptA
        ])
        XCTAssertEqual(cursorScrollOnB.error?.code, -32602, "pinned cursor scroll on display B must fail closed")

        let explicitScrollOnB = dispatchRPC(handler, method: "input.mouse.scroll", params: [
            "x": 1600,
            "y": 300,
            "dy": -10,
            "receipt": receiptA
        ])
        XCTAssertEqual(explicitScrollOnB.error?.code, -32602, "explicit scroll on display B must fail closed")

        // 5. Drag from display A onto display B, from display B onto display A, or wholly on B must fail closed.
        let dragAToB = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 200,
            "fromY": 200,
            "toX": 1600,
            "toY": 300,
            "receipt": receiptA
        ])
        XCTAssertEqual(dragAToB.error?.code, -32602, "drag from display A onto display B must fail closed")

        let dragBToA = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 1600,
            "fromY": 300,
            "toX": 200,
            "toY": 200,
            "receipt": receiptA
        ])
        XCTAssertEqual(dragBToA.error?.code, -32602, "drag from display B onto display A must fail closed")

        let dragOnlyB = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 1500,
            "fromY": 100,
            "toX": 1800,
            "toY": 400,
            "receipt": receiptA
        ])
        XCTAssertEqual(dragOnlyB.error?.code, -32602, "drag wholly on display B with display A receipt must fail closed")

        // 6. Cropped receipt sourceRectPt on display A rejects clicks outside sourceRectPt even on display A.
        let croppedReceiptA = makeReceiptDict(
            geometryRevision: 5,
            displayUuid: "DISP-A",
            spaceId: 42,
            sourceRectPt: ["x": 100.0, "y": 100.0, "width": 400.0, "height": 300.0],
            imagePx: ["width": 800.0, "height": 600.0],
            scale: 2.0
        )
        let outsideCropped = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 50,
            "y": 50,
            "receipt": croppedReceiptA
        ])
        XCTAssertEqual(outsideCropped.error?.code, -32602, "target outside cropped sourceRectPt must fail closed")

        XCTAssertTrue(synth.actions.isEmpty, "all out-of-sourceRectPt targets must synthesize ZERO input")

        // 7. Control: target strictly inside display A's sourceRectPt succeeds.
        let validClickOnA = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 200,
            "y": 200,
            "receipt": receiptA
        ])
        XCTAssertNil(validClickOnA.error, "valid click inside display A sourceRectPt must succeed")
        XCTAssertEqual(synth.actions, [.click(CGPoint(x: 200, y: 200), .left, 1)])
    }

    func testReceiptFreeClickAndScrollRejectNonFiniteCoordinatesInsteadOfCursorFallback() throws {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        synth.currentPosition = CGPoint(x: 400, y: 400)

        let nonFiniteCases: [(String, String, [String: Any])] = [
            ("click x='NaN' y=100", "input.mouse.click", ["x": "NaN", "y": 100]),
            ("scroll x='NaN' y=100", "input.mouse.scroll", ["x": "NaN", "y": 100, "dy": -5]),
            ("click x=Double.nan y=100", "input.mouse.click", ["x": Double.nan, "y": 100]),
            ("click x=100 y=Double.infinity", "input.mouse.click", ["x": 100, "y": Double.infinity]),
            ("scroll x='Infinity' y=100", "input.mouse.scroll", ["x": "Infinity", "y": 100, "dy": -5]),
            ("click x=100 y='-inf'", "input.mouse.click", ["x": 100, "y": "-inf"]),
            ("click partial x='NaN'", "input.mouse.click", ["x": "NaN"]),
            ("scroll partial y='Infinity'", "input.mouse.scroll", ["y": "Infinity", "dy": 2])
        ]

        for (label, method, params) in nonFiniteCases {
            let resp = dispatchRPC(handler, method: method, params: params)
            XCTAssertEqual(resp.error?.code, -32602, "case '\(label)' must reject with -32602 instead of cursor fallback")
        }

        // Also test JSON wire payload with `"x": "NaN", "y": 100` without receipt.
        let wireJSON = """
        {
          "type": "request",
          "request": {
            "id": "nan-wire-click",
            "method": "input.mouse.click",
            "params": {
              "x": "NaN",
              "y": 100
            }
          }
        }
        """
        let decoded = try decodeMessage(Data(wireJSON.utf8))
        guard let wireRequest = decoded.request else {
            XCTFail("expected decoded request")
            return
        }
        let exp = expectation(description: "wire NaN click")
        var wireResponse: Response?
        handler.handle(request: wireRequest) { resp in
            wireResponse = resp
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)
        XCTAssertEqual(wireResponse?.error?.code, -32602, "wire x='NaN', y=100 without receipt must fail with -32602")
        XCTAssertTrue(synth.actions.isEmpty, "non-finite receipt-free coordinates must synthesize ZERO input")

        // Absent x/y keys still preserve legacy cursor fallback.
        let absentXY = dispatchRPC(handler, method: "input.mouse.click", params: [:])
        XCTAssertNil(absentXY.error, "absent x/y without receipt must preserve cursor fallback")
        XCTAssertEqual(synth.actions, [.click(nil, .left, 1)])
    }

    func testExecutionBoundarySeqlockDetectsGeometryRevisionAdvanceDuringFreshnessRead() {
        final class SeqlockProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var _calls = 0
            private var _shouldAdvanceMidRead = true

            var calls: Int {
                lock.withLock { _calls }
            }

            var shouldAdvanceMidRead: Bool {
                get { lock.withLock { _shouldAdvanceMidRead } }
                set { lock.withLock { _shouldAdvanceMidRead = newValue } }
            }

            func recordCallAndShouldAdvance() -> Bool {
                lock.withLock {
                    _calls += 1
                    return _shouldAdvanceMidRead
                }
            }
        }

        let primary = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        let (handler, synth, stateProvider, notifier) = makeConfiguredHandler(
            displays: [primary],
            revision: 5
        )
        let probe = SeqlockProbe()

        // Inject a synchronous freshness provider that advances `notifier` DURING the read
        // while returning an otherwise matching snapshot. Only a seqlock check reading
        // `revBefore` and `revAfter` around the snapshot read catches this inconsistent read.
        handler.inputFreshnessProvider = {
            if probe.recordCallAndShouldAdvance() {
                notifier.notifyGeometryChanged(reason: "test.mid.freshness.read")
            }
            return stateProvider.currentFreshnessSnapshot()
        }

        let receiptRev5 = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        let racedResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 200,
            "y": 200,
            "receipt": receiptRev5
        ])
        XCTAssertEqual(
            racedResp.error?.code,
            -32003,
            "revision advance during inputFreshnessProvider() read MUST fail closed with ERR_STALE_RECEIPT (-32003)"
        )
        XCTAssertEqual(probe.calls, 1, "execution boundary must invoke inputFreshnessProvider")
        XCTAssertTrue(synth.actions.isEmpty, "seqlock mismatch must synthesize ZERO input")

        // Control: once revision is stable at 6 and provider does not mutate mid-read, receipt(6) succeeds.
        probe.shouldAdvanceMidRead = false
        let receiptRev6 = makeReceiptDict(geometryRevision: 6, displayUuid: "DISP-PRIMARY", spaceId: 42)
        let stableResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 200,
            "y": 200,
            "receipt": receiptRev6
        ])
        XCTAssertNil(stableResp.error, "stable seqlock read with matching revision must succeed")
        XCTAssertEqual(synth.actions, [.click(CGPoint(x: 200, y: 200), .left, 1)])
    }

    // MARK: - 7. Required Positive Finite Scale, Exact UInt32 ImageSize, Signed Int64 ptsNs, and Atomic Freshness Publication

    func testMissingNullOrInvalidScaleFailsClosedWith32602() throws {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )

        // 1. Missing `scale` key must fail closed with -32602.
        var missingScale = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        missingScale.removeValue(forKey: "scale")
        let missingResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 100,
            "y": 100,
            "receipt": missingScale
        ])
        XCTAssertEqual(missingResp.error?.code, -32602, "missing scale must fail closed with -32602")

        // 2. Explicit null, non-numeric, non-finite, zero, and negative scale values must fail closed.
        let badScaleValues: [(String, Any)] = [
            ("NSNull", NSNull()),
            ("Optional.none", Optional<Any>.none as Any),
            ("string", "2.0"),
            ("bool", true),
            ("zero", 0.0),
            ("negative", -2.0),
            ("NaN", Double.nan),
            ("Infinity", Double.infinity),
            ("-Infinity", -Double.infinity)
        ]
        for (label, badScale) in badScaleValues {
            let badReceipt = makeReceiptDict(
                geometryRevision: 5,
                displayUuid: "DISP-PRIMARY",
                spaceId: 42,
                scale: badScale
            )
            let resp = dispatchRPC(handler, method: "input.mouse.click", params: [
                "x": 100,
                "y": 100,
                "receipt": badReceipt
            ])
            XCTAssertEqual(resp.error?.code, -32602, "scale=\(label) must fail closed with -32602")
        }

        // 3. Real JSON wire payloads with omitted scale and explicit `"scale": null`.
        let wireCases: [(String, String)] = [
            ("missing", ""),
            ("null", "\"scale\": null,")
        ]
        for (label, scaleField) in wireCases {
            let wireJSON = """
            {
              "type": "request",
              "request": {
                "id": "bad-scale-\(label)",
                "method": "input.mouse.click",
                "params": {
                  "x": 100,
                  "y": 100,
                  "receipt": {
                    "receiptId": "rcpt-bad-scale",
                    "geometryRevision": 5,
                    "displayUuid": "DISP-PRIMARY",
                    "spaceId": 42,
                    "sourceRectPt": {"x": 0, "y": 0, "width": 1440, "height": 900},
                    "imagePx": {"width": 2880, "height": 1800},
                    \(scaleField)
                    "redactions": [],
                    "ptsNs": 123456789000
                  }
                }
              }
            }
            """
            let decoded = try decodeMessage(Data(wireJSON.utf8))
            guard let req = decoded.request else {
                XCTFail("expected decoded request for scale=\(label)")
                return
            }
            let exp = expectation(description: "wire scale \(label)")
            var response: Response?
            handler.handle(request: req) { resp in
                response = resp
                exp.fulfill()
            }
            wait(for: [exp], timeout: 2.0)
            XCTAssertEqual(response?.error?.code, -32602, "JSON wire scale=\(label) must fail closed with -32602")
        }

        XCTAssertTrue(synth.actions.isEmpty, "rejected scale receipts must synthesize ZERO input")
    }

    func testImagePxRequiresExactPositiveUInt32Dimensions() throws {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )

        let badImageSizes: [(String, [String: Any])] = [
            ("fractional width 0.5", ["width": 0.5, "height": 1800]),
            ("fractional width 100.5", ["width": 100.5, "height": 1800]),
            ("fractional height 100.5", ["width": 2880, "height": 100.5]),
            ("zero width", ["width": 0, "height": 1800]),
            ("zero height", ["width": 2880, "height": 0]),
            ("negative width", ["width": -1, "height": 1800]),
            ("NaN width", ["width": Double.nan, "height": 1800]),
            ("Infinity height", ["width": 2880, "height": Double.infinity]),
            ("exceeds UInt32.max (Int64)", ["width": Int64(4_294_967_296), "height": 1800]),
            ("exceeds UInt32.max (Double)", ["width": 4_294_967_296.0, "height": 1800]),
            ("height exceeds UInt32.max", ["width": 2880, "height": UInt64(4_294_967_296)]),
            ("bool width", ["width": true, "height": 1800]),
            ("string width", ["width": "2880", "height": 1800]),
            ("null width", ["width": NSNull(), "height": 1800])
        ]

        for (label, badSize) in badImageSizes {
            let receipt = makeReceiptDict(
                geometryRevision: 5,
                displayUuid: "DISP-PRIMARY",
                spaceId: 42,
                imagePx: badSize
            )
            let resp = dispatchRPC(handler, method: "input.mouse.click", params: [
                "imageX": 1,
                "imageY": 1,
                "receipt": receipt
            ])
            XCTAssertEqual(resp.error?.code, -32602, "imagePx case '\(label)' must fail closed with -32602")
        }

        // JSON wire payloads for fractional (0.5, 100.5) and out-of-range (4294967296).
        for (label, sizeJSON) in [
            ("width=0.5", "{\"width\": 0.5, \"height\": 1800}"),
            ("width=100.5", "{\"width\": 100.5, \"height\": 1800}"),
            ("width=4294967296", "{\"width\": 4294967296, \"height\": 1800}")
        ] {
            let wireJSON = """
            {
              "type": "request",
              "request": {
                "id": "bad-img-\(label)",
                "method": "input.mouse.click",
                "params": {
                  "imageX": 1,
                  "imageY": 1,
                  "receipt": {
                    "receiptId": "rcpt-bad-img",
                    "geometryRevision": 5,
                    "displayUuid": "DISP-PRIMARY",
                    "spaceId": 42,
                    "sourceRectPt": {"x": 0, "y": 0, "width": 1440, "height": 900},
                    "imagePx": \(sizeJSON),
                    "scale": 2.0,
                    "redactions": [],
                    "ptsNs": 123456789000
                  }
                }
              }
            }
            """
            let decoded = try decodeMessage(Data(wireJSON.utf8))
            guard let req = decoded.request else {
                XCTFail("expected decoded request for \(label)")
                return
            }
            let exp = expectation(description: "wire imagePx \(label)")
            var response: Response?
            handler.handle(request: req) { resp in
                response = resp
                exp.fulfill()
            }
            wait(for: [exp], timeout: 2.0)
            XCTAssertEqual(response?.error?.code, -32602, "JSON wire imagePx \(label) must fail closed with -32602")
        }

        XCTAssertTrue(synth.actions.isEmpty, "invalid imagePx dimensions must synthesize ZERO input")

        // Control: exact UInt32.max (4294967295) is accepted.
        let maxValidReceipt = makeReceiptDict(
            geometryRevision: 5,
            displayUuid: "DISP-PRIMARY",
            spaceId: 42,
            imagePx: ["width": UInt32.max, "height": UInt32.max]
        )
        let okResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "imageX": 0,
            "imageY": 0,
            "receipt": maxValidReceipt
        ])
        XCTAssertNil(okResp.error, "exact UInt32.max imagePx must be accepted")
        XCTAssertEqual(synth.actions, [.click(CGPoint(x: 0.0, y: 0.0), .left, 1)])
    }

    func testSignedInt64PtsNsGridStudioReceiptCompatibility() throws {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 7
        )

        // 1. Serialized grid-studio ObserveReceipt wire payload with negative signed i64 ptsNs.
        let negativeWireJSON = """
        {
          "type": "request",
          "request": {
            "id": "grid-studio-neg-pts",
            "method": "input.mouse.click",
            "params": {
              "imageX": 400,
              "imageY": 600,
              "receipt": {
                "receiptId": "rcpt-studio-neg-1",
                "geometryRevision": 7,
                "policyRevision": 3,
                "displayUuid": "DISP-PRIMARY",
                "spaceId": 42,
                "sourceRectPt": {"x": 0, "y": 0, "width": 1440, "height": 900},
                "imagePx": {"width": 2880, "height": 1800},
                "scale": 2.0,
                "redactions": [
                  {"rectPt": {"x": 800, "y": 600, "width": 100, "height": 50}, "tier": "hard", "reason": "secret"}
                ],
                "staleAfterMs": 3000,
                "ptsNs": -42500000
              }
            }
          }
        }
        """
        let decoded = try decodeMessage(Data(negativeWireJSON.utf8))
        guard let wireRequest = decoded.request else {
            XCTFail("expected decoded grid-studio request")
            return
        }
        let parsedReceipt = try ObserveReceiptGuard.parseOptionalReceipt(from: wireRequest.params)
        XCTAssertEqual(parsedReceipt?.ptsNs, -42_500_000, "negative i64 ptsNs must preserve exact signed Int64 value")

        let exp = expectation(description: "wire negative ptsNs rpc")
        var wireResponse: Response?
        handler.handle(request: wireRequest) { resp in
            wireResponse = resp
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)
        XCTAssertNil(wireResponse?.error, "grid-studio receipt with negative ptsNs must succeed")
        XCTAssertEqual(synth.actions, [.click(CGPoint(x: 200.0, y: 300.0), .left, 1)])

        // 2. Boundary signed Int64 values (Int64.min, 0, Int64.max) are accepted.
        for validPts: Int64 in [Int64.min, -1, 0, Int64.max] {
            let receipt = makeReceiptDict(geometryRevision: 7, displayUuid: "DISP-PRIMARY", spaceId: 42, ptsNs: validPts)
            let parsed = try ObserveReceiptGuard.parseReceipt(from: receipt)
            XCTAssertEqual(parsed.ptsNs, validPts)
        }

        // 3. Fractional, non-integer, null, missing, and > Int64.max ptsNs must fail closed with -32602.
        var missingPts = makeReceiptDict(geometryRevision: 7, displayUuid: "DISP-PRIMARY", spaceId: 42)
        missingPts.removeValue(forKey: "ptsNs")
        XCTAssertEqual(
            dispatchRPC(handler, method: "input.mouse.click", params: ["x": 100, "y": 100, "receipt": missingPts]).error?.code,
            -32602,
            "missing ptsNs must fail closed with -32602"
        )

        let badPtsValues: [(String, Any)] = [
            ("NSNull", NSNull()),
            ("Optional.none", Optional<Any>.none as Any),
            ("positive fractional", 12.5),
            ("negative fractional", -0.5),
            ("string", "-42500000"),
            ("bool", false),
            ("NaN", Double.nan),
            ("Infinity", Double.infinity),
            ("exceeds Int64.max", UInt64.max)
        ]
        for (label, badPts) in badPtsValues {
            let badReceipt = makeReceiptDict(geometryRevision: 7, displayUuid: "DISP-PRIMARY", spaceId: 42, ptsNs: badPts)
            let resp = dispatchRPC(handler, method: "input.mouse.click", params: [
                "x": 100,
                "y": 100,
                "receipt": badReceipt
            ])
            XCTAssertEqual(resp.error?.code, -32602, "ptsNs=\(label) must fail closed with -32602")
        }

        XCTAssertEqual(synth.actions.count, 1, "rejected ptsNs receipts must synthesize ZERO additional input")
    }

    func testDisplayUpdateAtomicallyAdvancesRevisionBeforeOrWithFreshnessSnapshot() async {
        let previousState = await StateManager.shared.getState()
        let notifier = GridGeometryNotifier()
        for _ in 0..<5 {
            notifier.notifyGeometryChanged(reason: "test.init")
        }

        let initialDisplay = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        await StateManager.shared.setGeometryNotifier(notifier)
        await StateManager.shared._test_setState(makeState(displays: [initialDisplay]))

        // 1. Direct guard invariant: a snapshot stamped ahead of currentRevision fails closed.
        let aheadSnapshot = ObserveFreshnessSnapshot(
            displays: [
                "DISP-PRIMARY": ObserveDisplayFreshness(
                    activeSpaceID: 42,
                    frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                    visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1055),
                    backingScaleFactor: 2.0
                )
            ],
            geometryRevision: 6
        )
        let parsedRev5 = try! ObserveReceiptGuard.parseReceipt(
            from: makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        )
        XCTAssertThrowsError(
            try ObserveReceiptGuard.validateFreshness(
                receipt: parsedRev5,
                currentGeometryRevision: 5,
                snapshot: aheadSnapshot
            )
        ) { error in
            XCTAssertEqual((error as? ObserveReceiptError)?.rpcCode, -32003)
        }

        // 2. Deterministic interleaving: inside onEventEmitted, both notifier.currentRevision and
        //    StateManager.shared.currentFreshnessSnapshot() MUST already reflect the new revision
        //    and updated bounds / visibleFrame.
        let obsLock = NSLock()
        var observedAtEmit: [(rev: Int, liveRev: Int, snapRev: Int?, frame: CGRect?, visibleFrame: CGRect?)] = []
        var expectedByRevision: [Int: (frame: CGRect, visibleFrame: CGRect)] = [
            5: (initialDisplay.frame!, initialDisplay.visibleFrame!)
        ]

        notifier.onEventEmitted = { newRev, _, _ in
            let liveRev = notifier.currentRevision
            let snap = StateManager.shared.currentFreshnessSnapshot()
            let disp = snap.displays["DISP-PRIMARY"]
            obsLock.withLock {
                observedAtEmit.append((newRev, liveRev, snap.geometryRevision, disp?.frame, disp?.visibleFrame))
                if let f = disp?.frame, let vf = disp?.visibleFrame {
                    expectedByRevision[newRev] = (f, vf)
                }
            }
        }

        // 2a. Execution-boundary end-to-end test: expanding bounds while queued behind a blocker
        //     must fail closed with -32003 (even though the expanded display still contains old sourceRectPt).
        let handler = MessageHandler()
        let synth = FakeInputSynthesizer()
        handler.inputSynthesizer = synth
        handler.inputStateProvider = StateManager.shared
        handler.geometryNotifier = notifier
        handler.finalizeRegistration()

        let blocker1Entered = DispatchSemaphore(value: 0)
        let blocker1Release = DispatchSemaphore(value: 0)
        synth.queue.async {
            blocker1Entered.signal()
            blocker1Release.wait()
        }
        XCTAssertEqual(blocker1Entered.wait(timeout: .now() + 2.0), .success)

        let click1Done = DispatchSemaphore(value: 0)
        var click1Resp: Response?
        let receiptRev5 = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        handler.handle(request: Request(
            id: "expand-queued",
            method: "input.mouse.click",
            params: ["x": AnyCodable(200), "y": AnyCodable(200), "receipt": AnyCodable(receiptRev5)]
        )) { resp in
            click1Resp = resp
            click1Done.signal()
        }
        // Let the pre-dispatch Task pass revision 5 and enqueue onto synth.queue.
        try? await Task.sleep(nanoseconds: 50_000_000)

        var expanded = initialDisplay
        expanded.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        expanded.visibleFrame = CGRect(x: 0, y: 25, width: 1920, height: 1055)
        await StateManager.shared._test_applyDisplays([expanded])

        blocker1Release.signal()
        XCTAssertEqual(click1Done.wait(timeout: .now() + 2.0), .success)

        // 2b. Execution-boundary end-to-end test: visibleFrame-only change (frame & scale unchanged!)
        //     while queued behind a blocker must ALSO fail closed with -32003.
        let revBeforeVisibleChange = notifier.currentRevision
        let blocker2Entered = DispatchSemaphore(value: 0)
        let blocker2Release = DispatchSemaphore(value: 0)
        synth.queue.async {
            blocker2Entered.signal()
            blocker2Release.wait()
        }
        XCTAssertEqual(blocker2Entered.wait(timeout: .now() + 2.0), .success)

        let click2Done = DispatchSemaphore(value: 0)
        var click2Resp: Response?
        let receiptRev6 = makeReceiptDict(
            geometryRevision: revBeforeVisibleChange,
            displayUuid: "DISP-PRIMARY",
            spaceId: 42,
            sourceRectPt: ["x": 0.0, "y": 0.0, "width": 1920.0, "height": 1080.0],
            imagePx: ["width": 3840, "height": 2160]
        )
        handler.handle(request: Request(
            id: "visible-frame-queued",
            method: "input.mouse.click",
            params: ["x": AnyCodable(200), "y": AnyCodable(200), "receipt": AnyCodable(receiptRev6)]
        )) { resp in
            click2Resp = resp
            click2Done.signal()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        var dockChanged = expanded
        dockChanged.visibleFrame = CGRect(x: 0, y: 40, width: 1920, height: 1040)
        await StateManager.shared._test_applyDisplays([dockChanged])

        blocker2Release.signal()
        XCTAssertEqual(click2Done.wait(timeout: .now() + 2.0), .success)

        // 3. Concurrent writer/reader interleaving stress test across 200 display updates
        //    (expanding bounds AND changing visibleFrame) verifying a reader NEVER sees
        //    a post-update snapshot under the pre-update revision.
        final class InterleaveCounters: @unchecked Sendable {
            private let lock = NSLock()
            var stop = false
            var reads = 0
            var violations: [String] = []
            func shouldStop() -> Bool { lock.withLock { stop } }
            func setStop() { lock.withLock { stop = true } }
            func recordRead() { lock.withLock { reads += 1 } }
            func recordViolation(_ msg: String) {
                lock.withLock {
                    if violations.count < 10 { violations.append(msg) }
                }
            }
            func summary() -> (Int, [String]) { lock.withLock { (reads, violations) } }
        }

        let counters = InterleaveCounters()
        let readerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            while !counters.shouldStop() {
                // Seqlock read: revBefore -> snapshot -> revAfter
                let revBefore = notifier.currentRevision
                let snap = StateManager.shared.currentFreshnessSnapshot()
                let revAfter = notifier.currentRevision
                counters.recordRead()

                if revBefore == revAfter {
                    if let snapRev = snap.geometryRevision, snapRev != revAfter {
                        counters.recordViolation(
                            "seqlock saw snap.geometryRevision=\(snapRev) with stable rev=\(revAfter)"
                        )
                    }
                    // Look up expected display geometry for revAfter once broadcast recorded it.
                    let expected = obsLock.withLock { expectedByRevision[revAfter] }
                    if let expected, let disp = snap.displays["DISP-PRIMARY"] {
                        if disp.frame != expected.frame || disp.visibleFrame != expected.visibleFrame {
                            counters.recordViolation(
                                "seqlock saw mismatched display geometry at rev=\(revAfter): got (\(String(describing: disp.frame)), \(String(describing: disp.visibleFrame))) expected (\(expected.frame), \(expected.visibleFrame))"
                            )
                        }
                    }
                }

                // Coherent atomic read under notifier's revision lock
                let (atomicRev, atomicSnap) = notifier.withCurrentRevision { rev in
                    (rev, StateManager.shared.currentFreshnessSnapshot())
                }
                if let snapRev = atomicSnap.geometryRevision, snapRev != atomicRev {
                    counters.recordViolation(
                        "atomic read saw snap.geometryRevision=\(snapRev) != rev=\(atomicRev)"
                    )
                }
            }
            readerDone.signal()
        }

        var current = dockChanged
        for i in 1...200 {
            if i % 2 == 1 {
                // Expand bounds
                current.frame = CGRect(x: 0, y: 0, width: 1920 + i, height: 1080 + i)
                current.visibleFrame = CGRect(x: 0, y: 40, width: 1920 + i, height: 1040 + i)
            } else {
                // Change visibleFrame only (frame unchanged)
                let topInset = 25 + (i % 40)
                current.visibleFrame = CGRect(
                    x: 0,
                    y: CGFloat(topInset),
                    width: current.frame!.width,
                    height: current.frame!.height - CGFloat(topInset)
                )
            }
            await StateManager.shared._test_applyDisplays([current])
        }

        counters.setStop()
        XCTAssertEqual(readerDone.wait(timeout: .now() + 2.0), .success)

        let emittedRecords = obsLock.withLock { observedAtEmit }
        let (totalReads, violations) = counters.summary()

        // Restore shared singleton state synchronously before asserting/returning.
        notifier.onEventEmitted = nil
        await StateManager.shared.setGeometryNotifier(nil)
        await StateManager.shared._test_setState(previousState)

        XCTAssertEqual(click1Resp?.error?.code, -32003, "queued click during display expansion must fail closed with -32003")
        XCTAssertEqual(click2Resp?.error?.code, -32003, "queued click during visibleFrame-only change must fail closed with -32003")
        XCTAssertTrue(synth.actions.isEmpty, "stale queued clicks must synthesize ZERO input")
        XCTAssertGreaterThanOrEqual(emittedRecords.count, 202)
        if emittedRecords.count >= 2 {
            XCTAssertEqual(emittedRecords[0].rev, 6)
            XCTAssertEqual(emittedRecords[0].liveRev, 6)
            XCTAssertEqual(emittedRecords[0].snapRev, 6)
            XCTAssertEqual(emittedRecords[0].frame, CGRect(x: 0, y: 0, width: 1920, height: 1080))

            XCTAssertEqual(emittedRecords[1].rev, 7)
            XCTAssertEqual(emittedRecords[1].liveRev, 7)
            XCTAssertEqual(emittedRecords[1].snapRev, 7)
            XCTAssertEqual(emittedRecords[1].visibleFrame, CGRect(x: 0, y: 40, width: 1920, height: 1040))
        }
        XCTAssertGreaterThan(totalReads, 0, "concurrent reader must execute reads during display updates")
        XCTAssertTrue(violations.isEmpty, "observed torn (revision, snapshot) reads: \(violations)")
    }

    func testStateManagerSkipsFreshnessRebuildOnUnrelatedWindowMutations() async throws {
        let previousState = await StateManager.shared.getState()
        let notifier = GridGeometryNotifier()
        notifier.notifyGeometryChanged(reason: "test.init")

        let primary = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        var seededState = makeState(displays: [primary])
        var win = WindowState(id: 9001)
        win.pid = 1234
        win.appName = "TestApp"
        win.title = "Initial"
        win.frame = CGRect(x: 10, y: 10, width: 400, height: 300)
        seededState.windows["9001"] = win

        await StateManager.shared.setGeometryNotifier(notifier)
        await StateManager.shared._test_setState(seededState)

        let baselinePublishes = StateManager.shared._test_freshnessPublishCount
        let baselineRev = notifier.currentRevision

        // Unrelated window/AX/metadata mutations must NOT rebuild/publish freshness snapshots
        // or bump geometryRevision.
        let ctx = EventContext(source: .manual(reason: "test"))
        try await StateManager.shared.handle(.windowMoved(windowID: 9001, frame: CGRect(x: 50, y: 50, width: 400, height: 300)), context: ctx)
        try await StateManager.shared.handle(.windowResized(windowID: 9001, frame: CGRect(x: 50, y: 50, width: 600, height: 450)), context: ctx)
        try await StateManager.shared.handle(.windowTitleChanged(windowID: 9001, title: "Updated Title"), context: ctx)
        await StateManager.shared.overrideActiveSpace(42)
        // Re-applying identical display list must also be a no-op.
        await StateManager.shared._test_applyDisplays([primary])

        let publishesAfterWindowMutations = StateManager.shared._test_freshnessPublishCount
        let revAfterWindowMutations = notifier.currentRevision

        // Mutating visibleFrame MUST publish once and bump revision once.
        var updatedDisplay = primary
        updatedDisplay.visibleFrame = CGRect(x: 0, y: 38, width: 1440, height: 862)
        await StateManager.shared._test_applyDisplays([updatedDisplay])

        let publishesAfterDisplayChange = StateManager.shared._test_freshnessPublishCount
        let revAfterDisplayChange = notifier.currentRevision

        // Restore shared singleton state synchronously before asserting/returning.
        await StateManager.shared.setGeometryNotifier(nil)
        await StateManager.shared._test_setState(previousState)

        XCTAssertEqual(publishesAfterWindowMutations, baselinePublishes, "unrelated window/AX mutations must not rebuild freshness snapshot")
        XCTAssertEqual(revAfterWindowMutations, baselineRev, "unrelated window/AX mutations must not bump geometryRevision")
        XCTAssertEqual(publishesAfterDisplayChange, baselinePublishes + 1, "display visibleFrame change must publish exactly once")
        XCTAssertEqual(revAfterDisplayChange, baselineRev + 1, "display visibleFrame change must bump geometryRevision once")
    }

    // MARK: - 8. Zero currentSpaceID Space-Transition Fail-Closed & Explicit Null Coordinates

    func testZeroCurrentSpaceIdFailsClosedDespiteCachedActiveSpace() async {
        // Display is mid-Space-transition (currentSpaceID == 0), while cached SpaceState
        // for that display still has isActive == true for space 42.
        let transitioningDisplay = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 0)
        var cachedSpace = SpaceState(id: 42, uuid: "SPACE-UUID-42", type: "user", displayUUID: "DISP-PRIMARY")
        cachedSpace.isActive = true

        var state = makeState(displays: [transitioningDisplay])
        state.spaces["42"] = cachedSpace

        // Direct guard & freshness snapshot checks must return nil (never fall back to cached space.isActive).
        XCTAssertNil(
            ObserveReceiptGuard.resolveActiveSpaceID(for: transitioningDisplay, in: state),
            "resolveActiveSpaceID must return nil when display.currentSpaceID == 0"
        )
        let snapshot = ObserveFreshnessSnapshot(state: state)
        XCTAssertNil(
            snapshot.displays["DISP-PRIMARY"]?.activeSpaceID,
            "ObserveFreshnessSnapshot must record activeSpaceID == nil when display.currentSpaceID == 0"
        )

        // End-to-end receipt-backed input RPCs must fail closed with -32003 and synthesize ZERO input.
        let (handler, synth, stateProvider, _) = makeConfiguredHandler(
            displays: [transitioningDisplay],
            revision: 5
        )
        stateProvider.setState(state)

        let receipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        let clickResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 200,
            "y": 200,
            "receipt": receipt
        ])
        XCTAssertEqual(clickResp.error?.code, -32003, "click during currentSpaceID==0 transition must fail closed with -32003")

        let moveResp = dispatchRPC(handler, method: "input.mouse.move", params: [
            "x": 200,
            "y": 200,
            "receipt": receipt
        ])
        XCTAssertEqual(moveResp.error?.code, -32003, "move during currentSpaceID==0 transition must fail closed with -32003")

        let scrollResp = dispatchRPC(handler, method: "input.mouse.scroll", params: [
            "x": 200,
            "y": 200,
            "dy": -5,
            "receipt": receipt
        ])
        XCTAssertEqual(scrollResp.error?.code, -32003, "scroll during currentSpaceID==0 transition must fail closed with -32003")

        let typeResp = dispatchRPC(handler, method: "input.key.type", params: [
            "text": "hello",
            "receipt": receipt
        ])
        XCTAssertEqual(typeResp.error?.code, -32003, "key.type during currentSpaceID==0 transition must fail closed with -32003")
        XCTAssertTrue(synth.actions.isEmpty, "currentSpaceID==0 space transition must synthesize ZERO input")

        // StateManager synchronous freshness snapshot must also transition activeSpaceID to nil
        // and bump geometryRevision when currentSpaceID drops to 0 despite cached space.isActive == true.
        let previousState = await StateManager.shared.getState()
        let notifier = GridGeometryNotifier()
        notifier.notifyGeometryChanged(reason: "test.init")
        await StateManager.shared.setGeometryNotifier(notifier)

        var activeState = makeState(displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)])
        activeState.spaces["42"] = cachedSpace
        await StateManager.shared._test_setState(activeState)
        let revBefore = notifier.currentRevision

        await StateManager.shared._test_applyDisplays([transitioningDisplay])
        let transitionSnap = StateManager.shared.currentFreshnessSnapshot()
        let revAfter = notifier.currentRevision

        // Restore shared singleton synchronously before assertions.
        await StateManager.shared.setGeometryNotifier(nil)
        await StateManager.shared._test_setState(previousState)

        XCTAssertNil(
            transitionSnap.displays["DISP-PRIMARY"]?.activeSpaceID,
            "StateManager freshness snapshot must report nil activeSpaceID when display.currentSpaceID == 0"
        )
        XCTAssertEqual(
            revAfter,
            revBefore + 1,
            "transitioning display.currentSpaceID from 42 to 0 must invalidate geometryRevision"
        )
    }

    func testExplicitNullCoordinateParamsFailClosedWith32602() throws {
        let (handler, synth, _, _) = makeConfiguredHandler(
            displays: [makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)],
            revision: 5
        )
        // Put cursor inside sourceRectPt so accidental cursor fallback would succeed instead of failing.
        synth.currentPosition = CGPoint(x: 200, y: 200)

        let receipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)

        let rejectedCases: [(String, String, [String: Any])] = [
            // Receipt-backed click with explicit null image/global coordinates
            ("click imageX=null imageY=null", "input.mouse.click", [
                "imageX": NSNull(), "imageY": NSNull(), "receipt": receipt
            ]),
            ("click x=null y=null", "input.mouse.click", [
                "x": NSNull(), "y": NSNull(), "receipt": receipt
            ]),
            ("click imageX=null only", "input.mouse.click", [
                "imageX": NSNull(), "receipt": receipt
            ]),
            ("click x=null only", "input.mouse.click", [
                "x": NSNull(), "receipt": receipt
            ]),
            ("click x=100 y=null", "input.mouse.click", [
                "x": 100, "y": NSNull(), "receipt": receipt
            ]),
            ("click x=100 y=100 imageX=null", "input.mouse.click", [
                "x": 100, "y": 100, "imageX": NSNull(), "receipt": receipt
            ]),
            ("click Optional.none imageX/imageY", "input.mouse.click", [
                "imageX": Optional<Any>.none as Any, "imageY": Optional<Any>.none as Any, "receipt": receipt
            ]),
            // Receipt-backed scroll with explicit null image/global coordinates
            ("scroll imageX=null imageY=null", "input.mouse.scroll", [
                "imageX": NSNull(), "imageY": NSNull(), "dy": -5, "receipt": receipt
            ]),
            ("scroll x=null y=null", "input.mouse.scroll", [
                "x": NSNull(), "y": NSNull(), "dy": -5, "receipt": receipt
            ]),
            ("scroll x=100 y=null", "input.mouse.scroll", [
                "x": 100, "y": NSNull(), "dy": -5, "receipt": receipt
            ]),
            // Receipt-backed move & drag with explicit null coordinates
            ("move imageX=null imageY=null", "input.mouse.move", [
                "imageX": NSNull(), "imageY": NSNull(), "receipt": receipt
            ]),
            ("move x=null y=null", "input.mouse.move", [
                "x": NSNull(), "y": NSNull(), "receipt": receipt
            ]),
            ("drag fromImageX/Y=null", "input.mouse.drag", [
                "fromImageX": NSNull(), "fromImageY": NSNull(),
                "toImageX": 200, "toImageY": 200,
                "receipt": receipt
            ]),
            ("drag fromX/Y=null", "input.mouse.drag", [
                "fromX": NSNull(), "fromY": NSNull(),
                "toX": 200, "toY": 200,
                "receipt": receipt
            ]),
            // Receipt-free image* keys with explicit null must also fail closed
            ("receipt-free click imageX=null imageY=null", "input.mouse.click", [
                "imageX": NSNull(), "imageY": NSNull()
            ]),
            ("receipt-free scroll imageX=null", "input.mouse.scroll", [
                "imageX": NSNull(), "dy": -5
            ])
        ]

        for (label, method, params) in rejectedCases {
            let resp = dispatchRPC(handler, method: method, params: params)
            XCTAssertEqual(resp.error?.code, -32602, "case '\(label)' must fail closed with -32602")
        }

        // Real JSON wire payloads with explicit JSON `null` on receipt-backed click and scroll.
        let wireCases: [(String, String, String)] = [
            ("wire click imageX/imageY null", "input.mouse.click", "\"imageX\": null, \"imageY\": null,"),
            ("wire click x/y null", "input.mouse.click", "\"x\": null, \"y\": null,"),
            ("wire scroll imageX/imageY null", "input.mouse.scroll", "\"imageX\": null, \"imageY\": null, \"dy\": -5,"),
            ("wire scroll x/y null", "input.mouse.scroll", "\"x\": null, \"y\": null, \"dy\": -5,")
        ]
        for (label, method, coordFields) in wireCases {
            let wireJSON = """
            {
              "type": "request",
              "request": {
                "id": "null-coord-\(UUID().uuidString.prefix(6))",
                "method": "\(method)",
                "params": {
                  \(coordFields)
                  "receipt": {
                    "receiptId": "rcpt-null-coord",
                    "geometryRevision": 5,
                    "displayUuid": "DISP-PRIMARY",
                    "spaceId": 42,
                    "sourceRectPt": {"x": 0, "y": 0, "width": 1440, "height": 900},
                    "imagePx": {"width": 2880, "height": 1800},
                    "scale": 2.0,
                    "redactions": [],
                    "ptsNs": 123456789000
                  }
                }
              }
            }
            """
            let decoded = try decodeMessage(Data(wireJSON.utf8))
            guard let req = decoded.request else {
                XCTFail("expected decoded request for \(label)")
                return
            }
            let exp = expectation(description: label)
            var response: Response?
            handler.handle(request: req) { resp in
                response = resp
                exp.fulfill()
            }
            wait(for: [exp], timeout: 2.0)
            XCTAssertEqual(response?.error?.code, -32602, "\(label) must fail closed with -32602")
        }

        XCTAssertTrue(synth.actions.isEmpty, "explicit null coordinate params must synthesize ZERO input")

        // Control: omitting all coordinate keys on receipt-backed click still pins and clicks at cursor.
        let omittedResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "receipt": receipt
        ])
        XCTAssertNil(omittedResp.error, "omitted coordinates on receipt-backed click must pin current cursor")
        XCTAssertEqual(synth.actions, [.click(CGPoint(x: 200, y: 200), .left, 1)])
    }

    // MARK: - 9. Display/Space Refresh Lookup Failure Invalidation & Mid-Synthesis Revalidation

    func testDisplayAndSpaceRefreshLookupFailureInvalidatesFreshness() async {
        let previousState = await StateManager.shared.getState()
        let notifier = GridGeometryNotifier()
        for _ in 0..<5 {
            notifier.notifyGeometryChanged(reason: "test.init")
        }

        let primary = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        await StateManager.shared.setGeometryNotifier(notifier)
        await StateManager.shared._test_setState(makeState(displays: [primary]))

        let handler = MessageHandler()
        let synth = FakeInputSynthesizer()
        handler.inputSynthesizer = synth
        handler.inputStateProvider = StateManager.shared
        handler.geometryNotifier = notifier
        handler.finalizeRegistration()

        // 1. Display refresh lookup failure (SLSCopyManagedDisplays returns nil) MUST immediately
        //    bump geometryRevision and publish an empty freshness snapshot so receipt-backed input
        //    fails closed with -32003 and synthesizes zero input.
        await StateManager.shared._test_refreshDisplays(managedDisplaysProvider: { nil })
        let revAfterDisplayFail = notifier.currentRevision
        let snapAfterDisplayFail = StateManager.shared.currentFreshnessSnapshot()

        // Even if refreshSpaces runs right after (as in handleDisplayConfigurationChanged),
        // it must NOT un-invalidate freshness using stale cached state.displays.
        let makeSpaceInfos: @Sendable () -> [NSDictionary] = {
            [[
                "Display Identifier": "DISP-PRIMARY",
                "Spaces": [
                    ["ManagedSpaceID": NSNumber(value: UInt64(42)), "uuid": "SPACE-42", "type": NSNumber(value: Int32(0))]
                ]
            ] as NSDictionary]
        }
        await StateManager.shared._test_refreshSpaces(managedDisplaySpacesProvider: makeSpaceInfos)
        let snapAfterSubsequentSpaceRefresh = StateManager.shared.currentFreshnessSnapshot()

        let receiptOldRev = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        let oldRevResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 200, "y": 200, "receipt": receiptOldRev
        ])
        let receiptBumpedRev = makeReceiptDict(geometryRevision: revAfterDisplayFail, displayUuid: "DISP-PRIMARY", spaceId: 42)
        let bumpedRevResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 200, "y": 200, "receipt": receiptBumpedRev
        ])
        let actionsWhileDisplayInvalid = synth.actions

        // 2. Subsequent successful refreshDisplays restores authoritative state and bumps revision.
        await StateManager.shared._test_refreshDisplays(
            managedDisplaysProvider: { ["DISP-PRIMARY"] },
            currentSpaceProvider: { _ in 42 },
            displayEnricher: { uuid, _, _, currentSpaceID in
                self.makePrimaryDisplay(uuid: uuid, spaceID: currentSpaceID)
            }
        )
        let revAfterRecovery = notifier.currentRevision
        let snapAfterRecovery = StateManager.shared.currentFreshnessSnapshot()

        let recoveredResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 200, "y": 200,
            "receipt": makeReceiptDict(geometryRevision: revAfterRecovery, displayUuid: "DISP-PRIMARY", spaceId: 42)
        ])

        // 3. Space refresh lookup failure (SLSCopyManagedDisplaySpaces returns nil) also invalidates freshness.
        await StateManager.shared._test_refreshSpaces(managedDisplaySpacesProvider: { nil })
        let revAfterSpacesFail = notifier.currentRevision
        let snapAfterSpacesFail = StateManager.shared.currentFreshnessSnapshot()

        let spacesFailResp = dispatchRPC(handler, method: "input.mouse.move", params: [
            "x": 250, "y": 250,
            "receipt": makeReceiptDict(geometryRevision: revAfterSpacesFail, displayUuid: "DISP-PRIMARY", spaceId: 42)
        ])

        // 4. Restore spaces cleanly, then verify refreshDisplayCurrentSpaces returning 0 fails closed.
        await StateManager.shared._test_refreshSpaces(managedDisplaySpacesProvider: makeSpaceInfos)
        let revBeforeSpaceZero = notifier.currentRevision
        await StateManager.shared._test_refreshDisplayCurrentSpaces(currentSpaceProvider: { _ in 0 })
        let revAfterSpaceZero = notifier.currentRevision
        let snapAfterSpaceZero = StateManager.shared.currentFreshnessSnapshot()

        let spaceZeroResp = dispatchRPC(handler, method: "input.mouse.scroll", params: [
            "x": 200, "y": 200, "dy": -5,
            "receipt": makeReceiptDict(geometryRevision: revAfterSpaceZero, displayUuid: "DISP-PRIMARY", spaceId: 42)
        ])
        let totalActions = synth.actions

        // Restore shared singleton synchronously before assertions.
        await StateManager.shared.setGeometryNotifier(nil)
        await StateManager.shared._test_setState(previousState)

        XCTAssertEqual(revAfterDisplayFail, 6, "display refresh failure must immediately bump geometryRevision")
        XCTAssertTrue(snapAfterDisplayFail.displays.isEmpty, "display refresh failure must publish empty invalidated snapshot")
        XCTAssertEqual(snapAfterDisplayFail.geometryRevision, 6)
        XCTAssertTrue(snapAfterSubsequentSpaceRefresh.displays.isEmpty, "refreshSpaces must not un-invalidate display refresh failure")
        XCTAssertEqual(oldRevResp.error?.code, -32003, "receipt from before display failure must fail closed with -32003")
        XCTAssertEqual(bumpedRevResp.error?.code, -32003, "receipt with bumped revision during display failure must fail closed with -32003")
        XCTAssertTrue(actionsWhileDisplayInvalid.isEmpty, "display lookup failure must synthesize ZERO input")

        XCTAssertEqual(revAfterRecovery, 7, "recovery refreshDisplays must bump revision cleanly")
        XCTAssertEqual(snapAfterRecovery.displays["DISP-PRIMARY"]?.activeSpaceID, 42)
        XCTAssertNil(recoveredResp.error, "receipt matching recovered revision must succeed")

        XCTAssertEqual(revAfterSpacesFail, 8, "refreshSpaces failure must bump geometryRevision")
        XCTAssertTrue(snapAfterSpacesFail.displays.isEmpty, "refreshSpaces failure must publish empty invalidated snapshot")
        XCTAssertEqual(spacesFailResp.error?.code, -32003, "receipt during spaces refresh failure must fail closed with -32003")

        XCTAssertEqual(revAfterSpaceZero, revBeforeSpaceZero + 1, "currentSpaceID lookup failure (0) must bump geometryRevision")
        XCTAssertNil(snapAfterSpaceZero.displays["DISP-PRIMARY"]?.activeSpaceID)
        XCTAssertEqual(spaceZeroResp.error?.code, -32003, "receipt after currentSpaceID==0 lookup failure must fail closed with -32003")
        XCTAssertEqual(totalActions, [.click(CGPoint(x: 200, y: 200), .left, 1)], "only the recovered click should have synthesized")
    }

    func testMidDragFreshnessStaleHaltsEarlyAndPostsMatchingMouseUpRelease() {
        let primary = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        let stateProvider = FakeReceiptStateProvider(state: makeState(displays: [primary]))
        let notifier = GridGeometryNotifier()
        for _ in 0..<5 {
            notifier.notifyGeometryChanged(reason: "test.init")
        }

        let lock = NSLock()
        var posted: [(CGEventType, CGPoint)] = []
        var dragEventsSeen = 0

        let prodSynth = InputSynthesizer(
            eventPoster: { ev, _ in
                let shouldAdvance: Bool = lock.withLock {
                    posted.append((ev.type, ev.location))
                    if ev.type == .leftMouseDragged {
                        dragEventsSeen += 1
                        return dragEventsSeen == 2
                    }
                    return false
                }
                if shouldAdvance {
                    // Advance geometryRevision mid-drag after step 2 of 6.
                    notifier.notifyGeometryChanged(reason: "test.mid.drag.stale")
                }
            },
            sleepFn: { _ in }
        )

        let handler = MessageHandler()
        handler.inputSynthesizer = prodSynth
        handler.inputStateProvider = stateProvider
        handler.geometryNotifier = notifier
        handler.finalizeRegistration()

        let receipt = makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        let resp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 100,
            "fromY": 100,
            "toX": 400,
            "toY": 400,
            "steps": 6,
            "receipt": receipt
        ])

        XCTAssertEqual(resp.error?.code, -32003, "mid-drag revision change MUST return ERR_STALE_RECEIPT (-32003)")

        let events = lock.withLock { posted }
        // Expected: mouseMoved(from), leftMouseDown(from), dragged(step 1), dragged(step 2), leftMouseUp(step 2)
        XCTAssertEqual(events.map(\.0), [
            .mouseMoved,
            .leftMouseDown,
            .leftMouseDragged,
            .leftMouseDragged,
            .leftMouseUp
        ], "mid-drag staleness must halt further drag steps and immediately release leftMouseUp")

        if events.count == 5 {
            // Step 2 of 6 from (100,100) to (400,400) is (200,200).
            let lastValid = CGPoint(x: 200, y: 200)
            XCTAssertEqual(events[3].1.x, lastValid.x, accuracy: 0.001)
            XCTAssertEqual(events[3].1.y, lastValid.y, accuracy: 0.001)
            XCTAssertEqual(events[4].1.x, lastValid.x, accuracy: 0.001, "mouseUp release must occur at last valid drag point")
            XCTAssertEqual(events[4].1.y, lastValid.y, accuracy: 0.001, "mouseUp release must occur at last valid drag point")
        }

        // Also test becoming stale immediately after mouseDown (before step 1):
        // must post matching mouseUp at `from` and ZERO drag events.
        lock.withLock {
            posted.removeAll()
            dragEventsSeen = 0
        }
        let revForDownStale = notifier.currentRevision
        let downLock = NSLock()
        var downEvents: [(CGEventType, CGPoint)] = []
        let downStaleSynth = InputSynthesizer(
            eventPoster: { ev, _ in
                downLock.withLock { downEvents.append((ev.type, ev.location)) }
                if ev.type == .leftMouseDown {
                    notifier.notifyGeometryChanged(reason: "test.after.mousedown.stale")
                }
            },
            sleepFn: { _ in }
        )
        handler.inputSynthesizer = downStaleSynth

        let downResp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": 120,
            "fromY": 140,
            "toX": 420,
            "toY": 440,
            "steps": 6,
            "receipt": makeReceiptDict(geometryRevision: revForDownStale, displayUuid: "DISP-PRIMARY", spaceId: 42)
        ])
        XCTAssertEqual(downResp.error?.code, -32003)
        let capturedDown = downLock.withLock { downEvents }
        XCTAssertEqual(capturedDown.map(\.0), [.mouseMoved, .leftMouseDown, .leftMouseUp])
        if capturedDown.count == 3 {
            XCTAssertEqual(capturedDown[2].1.x, 120, accuracy: 0.001, "mouseUp release must occur at drag origin when stale before step 1")
            XCTAssertEqual(capturedDown[2].1.y, 140, accuracy: 0.001)
        }
    }

    func testMidMultiClickAndMidTypeFreshnessStaleHaltEarlyWith32003() {
        let primary = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        let stateProvider = FakeReceiptStateProvider(state: makeState(displays: [primary]))
        let notifier = GridGeometryNotifier()
        for _ in 0..<5 {
            notifier.notifyGeometryChanged(reason: "test.init")
        }

        // 1. Multi-click (count=4): become stale right after click 1's mouseUp.
        let clickLock = NSLock()
        var clickEvents: [CGEventType] = []
        let clickSynth = InputSynthesizer(
            eventPoster: { ev, _ in
                let shouldAdvance: Bool = clickLock.withLock {
                    clickEvents.append(ev.type)
                    return ev.type == .leftMouseUp && clickEvents.filter { $0 == .leftMouseUp }.count == 1
                }
                if shouldAdvance {
                    notifier.notifyGeometryChanged(reason: "test.mid.multiclick.stale")
                }
            },
            sleepFn: { _ in }
        )

        let handler = MessageHandler()
        handler.inputSynthesizer = clickSynth
        handler.inputStateProvider = stateProvider
        handler.geometryNotifier = notifier
        handler.finalizeRegistration()

        let clickResp = dispatchRPC(handler, method: "input.mouse.click", params: [
            "x": 200,
            "y": 200,
            "count": 4,
            "receipt": makeReceiptDict(geometryRevision: 5, displayUuid: "DISP-PRIMARY", spaceId: 42)
        ])
        XCTAssertEqual(clickResp.error?.code, -32003, "mid-multi-click revision change must fail closed with -32003")
        XCTAssertEqual(
            clickLock.withLock { clickEvents },
            [.mouseMoved, .leftMouseDown, .leftMouseUp],
            "multi-click must halt after click 1 without posting clicks 2..4"
        )

        // 2. Multi-chunk key.type ("abcdefghijklmno" = 3 chunks of 5): become stale after chunk 1's keyUp.
        let revForType = notifier.currentRevision
        let typeLock = NSLock()
        var typeEvents: [CGEventType] = []
        let typeSynth = InputSynthesizer(
            eventPoster: { ev, _ in
                let shouldAdvance: Bool = typeLock.withLock {
                    typeEvents.append(ev.type)
                    return ev.type == .keyUp && typeEvents.filter { $0 == .keyUp }.count == 1
                }
                if shouldAdvance {
                    notifier.notifyGeometryChanged(reason: "test.mid.type.stale")
                }
            },
            sleepFn: { _ in }
        )
        handler.inputSynthesizer = typeSynth

        let typeResp = dispatchRPC(handler, method: "input.key.type", params: [
            "text": "abcdefghijklmno",
            "receipt": makeReceiptDict(geometryRevision: revForType, displayUuid: "DISP-PRIMARY", spaceId: 42)
        ])
        XCTAssertEqual(typeResp.error?.code, -32003, "mid-type revision change must fail closed with -32003")
        XCTAssertEqual(
            typeLock.withLock { typeEvents },
            [.keyDown, .keyUp],
            "type must halt after chunk 1's key-up without posting chunks 2..3"
        )

        // 3. Multi-repeat key.press (count=4): become stale after repeat 1's keyUp.
        let revForPress = notifier.currentRevision
        let pressLock = NSLock()
        var pressEvents: [CGEventType] = []
        let pressSynth = InputSynthesizer(
            eventPoster: { ev, _ in
                let shouldAdvance: Bool = pressLock.withLock {
                    pressEvents.append(ev.type)
                    return ev.type == .keyUp && pressEvents.filter { $0 == .keyUp }.count == 1
                }
                if shouldAdvance {
                    notifier.notifyGeometryChanged(reason: "test.mid.press.stale")
                }
            },
            sleepFn: { _ in }
        )
        handler.inputSynthesizer = pressSynth

        let pressResp = dispatchRPC(handler, method: "input.key.press", params: [
            "key": "a",
            "count": 4,
            "receipt": makeReceiptDict(geometryRevision: revForPress, displayUuid: "DISP-PRIMARY", spaceId: 42)
        ])
        XCTAssertEqual(pressResp.error?.code, -32003, "mid-press revision change must fail closed with -32003")
        XCTAssertEqual(
            pressLock.withLock { pressEvents },
            [.keyDown, .keyUp],
            "press must halt after repeat 1's key-up without posting repeats 2..4"
        )
    }

    // MARK: - 10. Post-stillFocused() Freshness Recheck & Precomputed Drag Waypoint Guard

    func testFreshnessRecheckAfterStillFocusedFailsClosedWithZeroEventsForTypeAndPress() {
        final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            @discardableResult
            func increment() -> Int {
                lock.withLock {
                    value += 1
                    return value
                }
            }
            var count: Int { lock.withLock { value } }
        }

        let primary = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        let stateProvider = FakeReceiptStateProvider(state: makeState(displays: [primary]))
        let notifier = GridGeometryNotifier()
        for _ in 0..<5 {
            notifier.notifyGeometryChanged(reason: "test.init")
        }

        let selfPid = getpid()
        let dummyWindow = AXUIElementCreateApplication(selfPid)

        // 1. input.key.press: geometryRevision advances inside stillFocused() -> -32003 & ZERO events.
        do {
            let lock = NSLock()
            var posted: [CGEventType] = []
            let focusChecks = AtomicCounter()

            let synth = InputSynthesizer(
                eventPoster: { ev, _ in
                    lock.withLock { posted.append(ev.type) }
                },
                sleepFn: { _ in }
            )

            let handler = MessageHandler()
            handler.inputSynthesizer = synth
            handler.inputStateProvider = stateProvider
            handler.geometryNotifier = notifier
            handler.inputFocusVerifier = { wid in
                .success(MessageHandler.FocusTarget(windowID: wid, pid: selfPid, window: dummyWindow))
            }
            handler.inputStillFocusedCheck = { _ in
                focusChecks.increment()
                notifier.notifyGeometryChanged(reason: "test.press.during.stillFocused")
                return true
            }
            handler.finalizeRegistration()

            let rev = notifier.currentRevision
            let resp = dispatchRPC(handler, method: "input.key.press", params: [
                "key": "a",
                "count": 1,
                "windowId": 101,
                "receipt": makeReceiptDict(geometryRevision: rev, displayUuid: "DISP-PRIMARY", spaceId: 42)
            ])

            XCTAssertEqual(resp.error?.code, -32003, "press must fail closed with -32003 when geometryRevision advances during stillFocused()")
            XCTAssertEqual(focusChecks.count, 1, "stillFocused() should have been called before failing closed")
            XCTAssertTrue(lock.withLock { posted.isEmpty }, "press must post ZERO CGEvents when stale after stillFocused()")
        }

        // 2. input.key.type: geometryRevision advances inside stillFocused() -> -32003 & ZERO events.
        do {
            let lock = NSLock()
            var posted: [CGEventType] = []
            let focusChecks = AtomicCounter()

            let synth = InputSynthesizer(
                eventPoster: { ev, _ in
                    lock.withLock { posted.append(ev.type) }
                },
                sleepFn: { _ in }
            )

            let handler = MessageHandler()
            handler.inputSynthesizer = synth
            handler.inputStateProvider = stateProvider
            handler.geometryNotifier = notifier
            handler.inputFocusVerifier = { wid in
                .success(MessageHandler.FocusTarget(windowID: wid, pid: selfPid, window: dummyWindow))
            }
            handler.inputStillFocusedCheck = { _ in
                focusChecks.increment()
                notifier.notifyGeometryChanged(reason: "test.type.during.stillFocused")
                return true
            }
            handler.finalizeRegistration()

            let rev = notifier.currentRevision
            let resp = dispatchRPC(handler, method: "input.key.type", params: [
                "text": "secret",
                "allowSecure": true,
                "windowId": 101,
                "receipt": makeReceiptDict(geometryRevision: rev, displayUuid: "DISP-PRIMARY", spaceId: 42)
            ])

            XCTAssertEqual(resp.error?.code, -32003, "type must fail closed with -32003 when geometryRevision advances during stillFocused()")
            XCTAssertEqual(focusChecks.count, 1, "stillFocused() should have been called before failing closed")
            XCTAssertTrue(lock.withLock { posted.isEmpty }, "type must post ZERO CGEvents when stale after stillFocused()")
        }

        // 3. activeSpaceID changes inside stillFocused() (without bumping geometryRevision) -> -32003 & ZERO events.
        do {
            let lock = NSLock()
            var posted: [CGEventType] = []

            let synth = InputSynthesizer(
                eventPoster: { ev, _ in
                    lock.withLock { posted.append(ev.type) }
                },
                sleepFn: { _ in }
            )

            let handler = MessageHandler()
            handler.inputSynthesizer = synth
            handler.inputStateProvider = stateProvider
            handler.geometryNotifier = notifier
            handler.inputFocusVerifier = { wid in
                .success(MessageHandler.FocusTarget(windowID: wid, pid: selfPid, window: dummyWindow))
            }
            handler.inputStillFocusedCheck = { _ in
                stateProvider.setState(self.makeState(displays: [self.makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 99)]))
                return true
            }
            handler.finalizeRegistration()

            let rev = notifier.currentRevision
            let resp = dispatchRPC(handler, method: "input.key.type", params: [
                "text": "hello",
                "allowSecure": true,
                "windowId": 101,
                "receipt": makeReceiptDict(geometryRevision: rev, displayUuid: "DISP-PRIMARY", spaceId: 42)
            ])
            stateProvider.setState(makeState(displays: [primary]))

            XCTAssertEqual(resp.error?.code, -32003, "type must fail closed with -32003 when activeSpaceID changes during stillFocused()")
            XCTAssertTrue(lock.withLock { posted.isEmpty }, "space change during stillFocused() must post ZERO CGEvents")
        }

        // 4. Multi-chunk type: chunk 1 posts normally, chunk 2's stillFocused() advances geometryRevision ->
        //    only chunk 1 is posted and chunk 2 fails closed with -32003.
        do {
            let lock = NSLock()
            var posted: [CGEventType] = []
            let focusChecks = AtomicCounter()

            let synth = InputSynthesizer(
                eventPoster: { ev, _ in
                    lock.withLock { posted.append(ev.type) }
                },
                sleepFn: { _ in }
            )

            let handler = MessageHandler()
            handler.inputSynthesizer = synth
            handler.inputStateProvider = stateProvider
            handler.geometryNotifier = notifier
            handler.inputFocusVerifier = { wid in
                .success(MessageHandler.FocusTarget(windowID: wid, pid: selfPid, window: dummyWindow))
            }
            handler.inputStillFocusedCheck = { _ in
                if focusChecks.increment() == 2 {
                    notifier.notifyGeometryChanged(reason: "test.type.chunk2.during.stillFocused")
                }
                return true
            }
            handler.finalizeRegistration()

            let rev = notifier.currentRevision
            let resp = dispatchRPC(handler, method: "input.key.type", params: [
                "text": "abcdefghij", // 2 chunks of 5 UTF-16 units
                "allowSecure": true,
                "windowId": 101,
                "receipt": makeReceiptDict(geometryRevision: rev, displayUuid: "DISP-PRIMARY", spaceId: 42)
            ])

            XCTAssertEqual(resp.error?.code, -32003)
            XCTAssertEqual(focusChecks.count, 2)
            XCTAssertEqual(lock.withLock { posted }, [.keyDown, .keyUp], "chunk 2 must post zero events when stale during stillFocused()")
        }
    }

    func testDragWaypointsUsesExactFinalEndpointNeverRoundingOntoRedaction() {
        let from = CGPoint(x: -1000.0, y: 10.0)
        let to = CGPoint(x: 0.99999999999999, y: 10.0)

        // Confirm the IEEE 754 hazard that the naive `from + (to - from) * 1.0` formula triggers.
        XCTAssertLessThan(to.x, 1.0)
        XCTAssertGreaterThanOrEqual(from.x + (to.x - from.x) * 1.0, 1.0, "naive final interpolation rounds onto x == 1.0")

        // Deterministic helper must return the exact supplied destination point for the final step.
        let waypoints = InputSynthesizer.dragWaypoints(from: from, to: to, steps: 12)
        XCTAssertEqual(waypoints.count, 12)
        XCTAssertEqual(waypoints.last, to, "final drag waypoint must equal exact supplied destination point")
        XCTAssertTrue(waypoints.allSatisfy { $0.x < 1.0 }, "no waypoint may round onto or past redaction boundary x=1")

        // End-to-end RPC test with real InputSynthesizer verifying every posted CGEvent stays strictly left of x=1.
        let spanDisplay = DisplayState(
            uuid: "DISP-SPAN",
            currentSpaceID: 42,
            spaces: [42],
            displayID: 1,
            name: "Spanning Display",
            frame: CGRect(x: -1200, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: -1200, y: 0, width: 1440, height: 900),
            backingScaleFactor: 2.0,
            isMain: true
        )
        let stateProvider = FakeReceiptStateProvider(state: makeState(displays: [spanDisplay]))
        let notifier = GridGeometryNotifier()
        for _ in 0..<5 {
            notifier.notifyGeometryChanged(reason: "test.init")
        }

        let lock = NSLock()
        var posted: [(CGEventType, CGPoint)] = []
        let prodSynth = InputSynthesizer(
            eventPoster: { ev, _ in
                lock.withLock { posted.append((ev.type, ev.location)) }
            },
            sleepFn: { _ in }
        )

        let handler = MessageHandler()
        handler.inputSynthesizer = prodSynth
        handler.inputStateProvider = stateProvider
        handler.geometryNotifier = notifier
        handler.finalizeRegistration()

        let receipt = makeReceiptDict(
            geometryRevision: 5,
            displayUuid: "DISP-SPAN",
            spaceId: 42,
            sourceRectPt: ["x": -1200.0, "y": 0.0, "width": 1440.0, "height": 900.0],
            imagePx: ["width": 2880.0, "height": 1800.0],
            scale: 2.0,
            redactions: [[
                "rectPt": ["x": 1.0, "y": 0.0, "width": 100.0, "height": 100.0],
                "tier": "hard",
                "reason": "redacted-at-x-1"
            ]]
        )

        let resp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": from.x,
            "fromY": from.y,
            "toX": to.x,
            "toY": to.y,
            "steps": 12,
            "receipt": receipt
        ])

        XCTAssertNil(resp.error, "drag strictly outside redaction must succeed: \(String(describing: resp.error))")

        let events = lock.withLock { posted }
        // mouseMoved + leftMouseDown + 12 leftMouseDragged + leftMouseUp = 15 events
        XCTAssertEqual(events.count, 15)
        for (idx, event) in events.enumerated() {
            XCTAssertLessThan(event.1.x, 1.0, "event[\(idx)] (\(event.0)) must never hit redaction boundary x=1")
        }
        let dragEvents = events.filter { $0.0 == .leftMouseDragged }
        XCTAssertEqual(dragEvents.count, 12)
        XCTAssertEqual(dragEvents.last?.1.x, to.x, "final drag event must use exact destination x")
        XCTAssertEqual(dragEvents.last?.1.y, to.y, "final drag event must use exact destination y")
        XCTAssertEqual(events.last?.0, .leftMouseUp)
        XCTAssertEqual(events.last?.1.x, to.x, "mouseUp must use exact destination x")
    }

    func testInterpolatedDragWaypointRoundingOntoRedactionRejectedBeforeMouseDown() {
        let from = CGPoint(x: 0.0, y: 0.0)
        let to = CGPoint(x: 10.0, y: 1.0)
        let steps = 3

        let waypoints = InputSynthesizer.dragWaypoints(from: from, to: to, steps: steps)
        XCTAssertEqual(waypoints.count, 3)
        let roundedWaypoint = waypoints[0]

        // Place a redaction rect whose bottom-right corner is exactly the rounded step-1 waypoint.
        // Because `10.0 * (1.0/3.0)` rounds down relative to `1.0 * (1.0/3.0)`, `roundedWaypoint`
        // lies strictly above the exact mathematical line y = x/10, so the exact mathematical segment
        // `from -> to` is strictly disjoint from `redactionRect`, while `waypoints[0]` lands on it.
        let redactionRect = CGRect(
            x: 0.0,
            y: roundedWaypoint.y,
            width: roundedWaypoint.x,
            height: 10.0
        )

        XCTAssertFalse(ObserveReceiptGuard.rect(redactionRect, contains: from), "start point must be outside redaction")
        XCTAssertFalse(ObserveReceiptGuard.rect(redactionRect, contains: to), "end point must be outside redaction")
        XCTAssertFalse(
            ObserveReceiptGuard.segment(from: from, to: to, intersects: redactionRect),
            "exact mathematical segment must be disjoint from redactionRect to isolate waypoint rounding"
        )
        XCTAssertTrue(
            ObserveReceiptGuard.rect(redactionRect, contains: roundedWaypoint),
            "synthesized step-1 waypoint must land on redactionRect"
        )

        let primary = makePrimaryDisplay(uuid: "DISP-PRIMARY", spaceID: 42)
        let stateProvider = FakeReceiptStateProvider(state: makeState(displays: [primary]))
        let notifier = GridGeometryNotifier()
        for _ in 0..<5 {
            notifier.notifyGeometryChanged(reason: "test.init")
        }

        let lock = NSLock()
        var posted: [(CGEventType, CGPoint)] = []
        let prodSynth = InputSynthesizer(
            eventPoster: { ev, _ in
                lock.withLock { posted.append((ev.type, ev.location)) }
            },
            sleepFn: { _ in }
        )

        let handler = MessageHandler()
        handler.inputSynthesizer = prodSynth
        handler.inputStateProvider = stateProvider
        handler.geometryNotifier = notifier
        handler.finalizeRegistration()

        let receipt = makeReceiptDict(
            geometryRevision: 5,
            displayUuid: "DISP-PRIMARY",
            spaceId: 42,
            redactions: [[
                "rectPt": [
                    "x": Double(redactionRect.origin.x),
                    "y": Double(redactionRect.origin.y),
                    "width": Double(redactionRect.size.width),
                    "height": Double(redactionRect.size.height)
                ],
                "tier": "hard",
                "reason": "rounded-waypoint-hit"
            ]]
        )

        let resp = dispatchRPC(handler, method: "input.mouse.drag", params: [
            "fromX": from.x,
            "fromY": from.y,
            "toX": to.x,
            "toY": to.y,
            "steps": steps,
            "receipt": receipt
        ])

        XCTAssertEqual(
            resp.error?.code,
            -32002,
            "interpolated drag waypoint rounding onto a redaction rect must fail closed with ERR_REDACTED_TARGET (-32002)"
        )
        XCTAssertTrue(
            lock.withLock { posted.isEmpty },
            "redacted waypoint must be caught BEFORE mouseMoved/mouseDown with ZERO posted events"
        )
    }
}
