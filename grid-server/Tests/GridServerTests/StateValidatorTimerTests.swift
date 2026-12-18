import XCTest
@testable import GridServer

// Tests for StateValidator timer overlap coalescing, dedicated AX queue
// offloading, demoted per-tick start/end logging, and srv.alive cadence.

private final class BlockingStateProvider: StateProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var state: WindowManagerState
    private var _getStateCallCount: Int = 0
    private var blockFirstCall: Bool
    private var firstCallEnteredContinuation: CheckedContinuation<Void, Never>?
    private var firstCallEntered = false
    private var releaseGateContinuation: CheckedContinuation<Void, Never>?
    private var gateReleased = false

    init(state: WindowManagerState = WindowManagerState(), blockFirstCall: Bool = false) {
        self.state = state
        self.blockFirstCall = blockFirstCall
    }

    var getStateCallCount: Int {
        lock.withLock { _getStateCallCount }
    }

    func waitForFirstCallToEnter() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyEntered: Bool = lock.withLock {
                if firstCallEntered { return true }
                firstCallEnteredContinuation = continuation
                return false
            }
            if alreadyEntered {
                continuation.resume()
            }
        }
    }

    func releaseFirstCall() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            gateReleased = true
            let c = releaseGateContinuation
            releaseGateContinuation = nil
            return c
        }
        cont?.resume()
    }

    func getState() async -> WindowManagerState {
        let shouldBlock: Bool = lock.withLock {
            _getStateCallCount += 1
            return blockFirstCall && _getStateCallCount == 1
        }
        if shouldBlock {
            let enterCont: CheckedContinuation<Void, Never>? = lock.withLock {
                firstCallEntered = true
                let c = firstCallEnteredContinuation
                firstCallEnteredContinuation = nil
                return c
            }
            enterCont?.resume()

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let alreadyReleased: Bool = lock.withLock {
                    if gateReleased { return true }
                    releaseGateContinuation = continuation
                    return false
                }
                if alreadyReleased {
                    continuation.resume()
                }
            }
        }
        return lock.withLock { state }
    }

    func refreshWindowAXProperties(_ windowID: UInt32) async -> WindowState? {
        return nil
    }
}

private final class RecordedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(ev: String, ts: TimeInterval)] = []

    func append(_ ev: String) {
        let now = Date().timeIntervalSinceReferenceDate
        lock.withLock {
            items.append((ev, now))
        }
    }

    func count(of ev: String) -> Int {
        lock.withLock { items.filter { $0.ev == ev }.count }
    }

    func timestamps(of ev: String) -> [TimeInterval] {
        lock.withLock { items.filter { $0.ev == ev }.map(\.ts) }
    }

    func reset() {
        lock.withLock { items.removeAll() }
    }
}

final class StateValidatorTimerTests: XCTestCase {

    // Overlapping 30s ticks must be skipped with `validate.skip.busy` while a
    // previous tick is in flight. stateProvider.getState() must only be called
    // after claiming the slot, and no queued ticks may drain after the slow
    // tick finishes.
    func testOverlappingTicksAreSkippedWithoutQueueing() async throws {
        let events = RecordedEvents()
        JSONLogger.shared._test_observer = { ev in
            events.append(ev)
        }
        defer { JSONLogger.shared._test_observer = nil }

        let gridState = GridState()
        let provider = BlockingStateProvider(blockFirstCall: true)
        let validator = StateValidator(
            gridState: gridState,
            stateProvider: provider,
            connectionID: 0,
            validationInterval: 0.04,
            timerLeeway: .milliseconds(2),
            debugLogging: false
        )

        await validator.start()
        defer {
            Task { await validator.stop() }
        }

        // Wait until the first timer tick claims the slot and blocks in getState().
        await provider.waitForFirstCallToEnter()

        // Let ~5 timer intervals elapse while the first tick is still in flight.
        try await Task.sleep(nanoseconds: 220_000_000)

        // Overlapping ticks must NOT have called getState() or queued tasks.
        XCTAssertEqual(
            provider.getStateCallCount, 1,
            "Overlapping ticks must not call stateProvider.getState() before claiming the slot"
        )
        XCTAssertGreaterThanOrEqual(
            events.count(of: "validate.skip.busy"), 2,
            "Overlapping ticks while busy must emit validate.skip.busy"
        )

        // Stop the timer before releasing the first call so we can verify
        // zero queued ticks drain after the stalled tick finishes.
        await validator.stop()
        provider.releaseFirstCall()

        // Give the finishing tick time to complete.
        try await Task.sleep(nanoseconds: 50_000_000)

        let tickCount = await validator.peekHeartbeatTickCount()
        XCTAssertEqual(
            tickCount, 1,
            "No queued backlog ticks should drain after the stalled tick completes"
        )
        XCTAssertEqual(
            provider.getStateCallCount, 1,
            "getState() must still have been called only once"
        )
    }

    // Even after a multi-interval stall, resuming normal ticks must never cause
    // srv.alive to burst faster than the configured cadence (2 * validationInterval).
    func testSrvAliveNeverBurstsAfterStall() async throws {
        let events = RecordedEvents()
        JSONLogger.shared._test_observer = { ev in
            events.append(ev)
        }
        defer { JSONLogger.shared._test_observer = nil }

        let interval: TimeInterval = 0.05
        let gridState = GridState()
        let provider = BlockingStateProvider(blockFirstCall: true)
        let validator = StateValidator(
            gridState: gridState,
            stateProvider: provider,
            connectionID: 0,
            validationInterval: interval,
            timerLeeway: .milliseconds(2),
            debugLogging: false
        )

        await validator.start()

        // Stall the first tick across ~4 intervals.
        await provider.waitForFirstCallToEnter()
        try await Task.sleep(nanoseconds: 200_000_000)
        provider.releaseFirstCall()

        // Let normal ticks run for ~350ms (~7 intervals -> ~3-4 srv.alive max).
        try await Task.sleep(nanoseconds: 350_000_000)
        await validator.stop()

        let aliveTimes = events.timestamps(of: "srv.alive")
        XCTAssertGreaterThanOrEqual(
            aliveTimes.count, 1,
            "srv.alive should emit once normal ticks resume"
        )
        for i in 1..<aliveTimes.count {
            let delta = aliveTimes[i] - aliveTimes[i - 1]
            XCTAssertGreaterThanOrEqual(
                delta, interval * 1.4,
                "srv.alive bursted too quickly: delta=\(delta)s for interval=\(interval)s"
            )
        }
    }

    // Rapid back-to-back direct validate(wmState:) calls (e.g. wake storms)
    // must also never burst srv.alive faster than the configured cadence.
    func testSrvAliveNeverBurstsOnRapidDirectValidateCalls() async {
        let events = RecordedEvents()
        JSONLogger.shared._test_observer = { ev in
            events.append(ev)
        }
        defer { JSONLogger.shared._test_observer = nil }

        let gridState = GridState()
        let provider = BlockingStateProvider()
        let validator = StateValidator(
            gridState: gridState,
            stateProvider: provider,
            connectionID: 0,
            validationInterval: 10.0,
            debugLogging: false
        )

        let wmState = WindowManagerState()
        for _ in 0..<10 {
            await validator.validate(wmState: wmState)
        }

        XCTAssertEqual(
            events.count(of: "srv.alive"), 1,
            "Rapid direct validate() calls within one cadence window must emit at most 1 srv.alive"
        )
    }

    // AXWindowOracle.windowIDs(pid:) in pruneAXOrphanedWindows must execute on
    // the dedicated non-cooperative DispatchQueue rather than Swift's cooperative pool.
    func testAXPruningRunsOnDedicatedNonCooperativeQueue() async {
        let gridState = GridState()
        await gridState._test_setLayout(spaceID: "1", layoutID: "two-col")
        await gridState.assignWindow(1001, toCellID: "a", inSpace: "1")

        var wmState = WindowManagerState()
        var display = DisplayState(uuid: "main", currentSpaceID: 1, spaces: [1])
        display.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        display.visibleFrame = display.frame
        wmState.displays = [display]
        wmState.spaces["1"] = SpaceState(id: 1, uuid: "u1", type: "user", displayUUID: "main")
        var win = WindowState(id: 1001)
        win.pid = 42424
        win.spaces = [1]
        wmState.windows["1001"] = win

        let recordedQueues = RecordedEvents()

        let provider = BlockingStateProvider(state: wmState)
        let validator = StateValidator(
            gridState: gridState,
            stateProvider: provider,
            connectionID: 0,
            debugLogging: false,
            axWindowIDsProvider: { _ in
                let label = String(cString: __dispatch_queue_get_label(nil))
                recordedQueues.append(label)
                return Set([1001])
            }
        )

        let pruned = await validator._test_pruneAXOrphanedWindows(wmState: wmState)
        XCTAssertEqual(pruned, 0)

        XCTAssertEqual(
            recordedQueues.count(of: "com.thegrid.statevalidator.ax"), 1,
            "AX queries in pruneAXOrphanedWindows must run on the dedicated non-cooperative com.thegrid.statevalidator.ax queue"
        )
    }

    // Quiet ticks must suppress per-tick validate.start / validate.end;
    // ticks that perform pruning emit validate.end; debugLogging emits both.
    func testValidateStartEndDemotedOnQuietTicks() async {
        let events = RecordedEvents()
        JSONLogger.shared._test_observer = { ev in
            events.append(ev)
        }
        defer { JSONLogger.shared._test_observer = nil }

        // 1. Quiet tick (default debugLogging = false) -> no validate.start / validate.end
        let gridState = GridState()
        let wmState = WindowManagerState()
        let quietValidator = StateValidator(
            gridState: gridState,
            stateProvider: BlockingStateProvider(state: wmState),
            connectionID: 0,
            debugLogging: false
        )
        await quietValidator.validate(wmState: wmState)
        XCTAssertEqual(events.count(of: "validate.start"), 0)
        XCTAssertEqual(events.count(of: "validate.end"), 0)

        // 2. Tick with actual work (dead space pruned) -> validate.end emitted, validate.start omitted
        events.reset()
        await gridState._test_setLayout(spaceID: "999", layoutID: "two-col")
        await quietValidator.validate(wmState: wmState)
        XCTAssertEqual(events.count(of: "validate.start"), 0)
        XCTAssertEqual(events.count(of: "validate.space.prune"), 1)
        XCTAssertEqual(events.count(of: "validate.end"), 1)

        // 3. Debug mode -> both validate.start and validate.end emitted even on quiet ticks
        events.reset()
        let debugValidator = StateValidator(
            gridState: GridState(),
            stateProvider: BlockingStateProvider(state: wmState),
            connectionID: 0,
            debugLogging: true
        )
        await debugValidator.validate(wmState: wmState)
        XCTAssertEqual(events.count(of: "validate.start"), 1)
        XCTAssertEqual(events.count(of: "validate.end"), 1)
    }
}
