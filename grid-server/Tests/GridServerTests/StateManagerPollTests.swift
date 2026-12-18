import XCTest
import CoreGraphics
@testable import GridServer

final class StateManagerPollTests: XCTestCase {

    // MARK: - Helpers

    private func makeDisplay(
        uuid: String = "DISP-1",
        currentSpaceID: UInt64 = 10,
        spaces: [UInt64] = [10, 20],
        frame: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    ) -> DisplayState {
        DisplayState(
            uuid: uuid,
            currentSpaceID: currentSpaceID,
            spaces: spaces,
            displayID: 1,
            name: "TestDisplay",
            frame: frame,
            visibleFrame: frame,
            backingScaleFactor: 2.0,
            isMain: true
        )
    }

    private func makeCGWindowInfo(
        wid: UInt32,
        pid: pid_t,
        title: String = "TestWindow",
        frame: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600),
        isOnScreen: Bool = true
    ) -> [String: Any] {
        [
            kCGWindowNumber as String: wid,
            kCGWindowOwnerPID as String: pid,
            kCGWindowName as String: title,
            kCGWindowBounds as String: [
                "X": frame.origin.x,
                "Y": frame.origin.y,
                "Width": frame.size.width,
                "Height": frame.size.height
            ] as [String: CGFloat],
            "kCGWindowIsOnscreen": isOnScreen ? 1 : 0
        ]
    }

    private func makeBaseState(pids: [pid_t], windows: [WindowState] = []) -> WindowManagerState {
        var wm = WindowManagerState()
        wm.displays = [makeDisplay()]
        for pid in pids {
            wm.applications[String(pid)] = ApplicationState._test_make(pid: pid, name: "App\(pid)")
        }
        for w in windows {
            wm.windows[String(w.id)] = w
        }
        return wm
    }

    // MARK: - #60 Tombstone Skip on Resurrection

    func testPollSkipsTombstonedWindowWithinGrace() async {
        let sm = StateManager.shared
        await sm._test_resetPollState()
        await sm._test_setState(makeBaseState(pids: [42]))

        let baseNow: CFAbsoluteTime = 10_000.0
        await sm._test_noteRemoval(501, at: baseNow)

        let axCallCount = LockedCounter()
        let windowList = [makeCGWindowInfo(wid: 501, pid: 42, title: "ZombieWindow")]
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [501: [10]],
            now: baseNow + 1.0,
            axFetcher: { _ in
                axCallCount.increment()
                return [:]
            }
        )

        let state = await sm.getState()
        XCTAssertNil(
            state.windows["501"],
            "Tombstoned window within grace must be skipped, not resurrected"
        )
        XCTAssertEqual(axCallCount.value, 0, "Skipped resurrection must not trigger AX query")
    }

    func testPollAddsWindowAfterTombstoneExpires() async {
        let sm = StateManager.shared
        await sm._test_resetPollState()
        await sm._test_setState(makeBaseState(pids: [42]))

        let baseNow: CFAbsoluteTime = 10_000.0
        await sm._test_noteRemoval(502, at: baseNow)

        let windowList = [makeCGWindowInfo(wid: 502, pid: 42, title: "ReusedWindow")]
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [502: [10]],
            now: baseNow + 10.0,
            axFetcher: { _ in
                var props = StateManager.AXWindowProperties()
                props.role = "AXWindow"
                props.subrole = "AXStandardWindow"
                return [502: props]
            }
        )

        let state = await sm.getState()
        XCTAssertNotNil(state.windows["502"], "Window must be added once tombstone grace expires")
        XCTAssertEqual(state.windows["502"]?.role, "AXWindow")
        XCTAssertEqual(state.windows["502"]?.spaces, [10])
    }

    func testPollAddsUntombstonedTrackedWindow() async {
        let sm = StateManager.shared
        await sm._test_resetPollState()
        await sm._test_setState(makeBaseState(pids: [42]))

        let windowList = [makeCGWindowInfo(wid: 503, pid: 42, title: "FreshWindow")]
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [503: [10]],
            now: 10_000.0,
            axFetcher: { _ in
                var props = StateManager.AXWindowProperties()
                props.role = "AXWindow"
                return [503: props]
            }
        )

        let state = await sm.getState()
        XCTAssertNotNil(state.windows["503"], "Untombstoned tracked window must be added")
    }

    // MARK: - Batched Space Lookup

    func testBatchQuerySpacesEmptyInputMakesZeroCalls() {
        var spacesCalls = 0
        var perSpaceCalls = 0

        let result = StateManager.batchQuerySpaces(
            windowIDs: [],
            spacesForWindows: { _ in
                spacesCalls += 1
                return []
            },
            windowsInSpace: { _ in
                perSpaceCalls += 1
                return []
            }
        )

        XCTAssertEqual(result, [:])
        XCTAssertEqual(spacesCalls, 0)
        XCTAssertEqual(perSpaceCalls, 0)
    }

    func testBatchQuerySpacesBatchesSingleSpacesCallAndInvertsPerOccupiedSpace() {
        var spacesCalls = 0
        var queriedSpaces: [UInt64] = []

        // 10 -> [101, 103, 999(untracked)], 20 -> [102, 103(sticky)]
        // wid 104 is in no space -> []
        let spaceMembers: [UInt64: [UInt32]] = [
            10: [101, 103, 999],
            20: [102, 103]
        ]

        let result = StateManager.batchQuerySpaces(
            windowIDs: [101, 102, 103, 104],
            spacesForWindows: { wids in
                spacesCalls += 1
                XCTAssertEqual(wids, [101, 102, 103, 104])
                // Include a duplicate space ID to verify deduplication.
                return [10, 20, 10]
            },
            windowsInSpace: { sid in
                queriedSpaces.append(sid)
                return spaceMembers[sid] ?? []
            }
        )

        XCTAssertEqual(spacesCalls, 1, "SLSCopySpacesForWindows must be called exactly once")
        XCTAssertEqual(queriedSpaces, [10, 20], "Each unique occupied space must be queried once")
        XCTAssertEqual(result?[101], [10])
        XCTAssertEqual(result?[102], [20])
        XCTAssertEqual(result?[103], [10, 20])
        XCTAssertEqual(result?[104], [])
        XCTAssertNil(result?[999], "Untracked window IDs must not appear in result")
    }

    func testBatchQuerySpacesNoOccupiedSpacesSkipsPerSpaceCalls() {
        var spacesCalls = 0
        var perSpaceCalls = 0

        let result = StateManager.batchQuerySpaces(
            windowIDs: [1, 2, 3],
            spacesForWindows: { _ in
                spacesCalls += 1
                return []
            },
            windowsInSpace: { _ in
                perSpaceCalls += 1
                return []
            }
        )

        XCTAssertEqual(spacesCalls, 1)
        XCTAssertEqual(perSpaceCalls, 0)
        XCTAssertEqual(result, [1: [], 2: [], 3: []])
    }

    func testBatchQuerySpacesPropagatesFailureAsNil() {
        // Failure in initial SLSCopySpacesForWindows
        let fail1 = StateManager.batchQuerySpaces(
            windowIDs: [1, 2],
            spacesForWindows: { _ in nil },
            windowsInSpace: { _ in [1, 2] }
        )
        XCTAssertNil(fail1, "Nil from spacesForWindows must propagate as nil failure")

        // Failure in per-space inversion
        let fail2 = StateManager.batchQuerySpaces(
            windowIDs: [1, 2],
            spacesForWindows: { _ in [10, 20] },
            windowsInSpace: { sid in sid == 10 ? [1] : nil }
        )
        XCTAssertNil(fail2, "Nil from windowsInSpace must propagate as nil failure")
    }

    func testPollAppliesBatchedSpacesAndPreservesOnNilFailure() async {
        let sm = StateManager.shared
        await sm._test_resetPollState()

        var win = WindowState(id: 601)
        win.pid = 42
        win.role = "AXWindow"
        win.spaces = [10]
        win.frame = CGRect(x: 100, y: 100, width: 800, height: 600)
        win.lastUpdated = Date(timeIntervalSince1970: 1000)

        await sm._test_setState(makeBaseState(pids: [42], windows: [win]))

        // Window moved to inactive space 20 (off-screen) -> batchedSpaces updates it to [20].
        let windowList = [makeCGWindowInfo(wid: 601, pid: 42, isOnScreen: false)]
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [601: [20]],
            now: 10_000.0,
            axFetcher: { _ in [:] }
        )

        var state = await sm.getState()
        XCTAssertEqual(state.windows["601"]?.spaces, [20])

        // Make lastUpdated older again so next poll updates, then pass batchedSpaces: nil (failure).
        var updatedWin = state.windows["601"]!
        updatedWin.lastUpdated = Date(timeIntervalSince1970: 1000)
        state.windows["601"] = updatedWin
        await sm._test_setState(state)

        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: nil,
            now: 10_003.0,
            axFetcher: { _ in [:] }
        )

        state = await sm.getState()
        XCTAssertEqual(
            state.windows["601"]?.spaces,
            [20],
            "SkyLight failure (nil batchedSpaces) must preserve existing space assignment"
        )
    }

    // MARK: - Per-PID Batched AX Backoff (role == nil)

    func testPollBatchesNilRoleAXByPIDAndBacksOffExponentially() async {
        let sm = StateManager.shared
        await sm._test_resetPollState()

        var w1 = WindowState(id: 701)
        w1.pid = 100
        w1.role = nil
        w1.lastUpdated = Date(timeIntervalSince1970: 1000)

        var w2 = WindowState(id: 702)
        w2.pid = 100
        w2.role = nil
        w2.lastUpdated = Date(timeIntervalSince1970: 1000)

        var w3 = WindowState(id: 703)
        w3.pid = 200
        w3.role = nil
        w3.lastUpdated = Date(timeIntervalSince1970: 1000)

        await sm._test_setState(makeBaseState(pids: [100, 200], windows: [w1, w2, w3]))

        let windowList = [
            makeCGWindowInfo(wid: 701, pid: 100),
            makeCGWindowInfo(wid: 702, pid: 100),
            makeCGWindowInfo(wid: 703, pid: 200)
        ]

        let recordedBatches = LockedArray<[pid_t: [UInt32]]>()
        let resetLastUpdated: () async -> Void = {
            var s = await sm.getState()
            for key in ["701", "702", "703"] {
                s.windows[key]?.lastUpdated = Date(timeIntervalSince1970: 1000)
            }
            await sm._test_setState(s)
        }

        // Tick 1: all 3 windows queried in ONE per-PID batch; AX returns empty (nil role)
        // -> streak=1, retryAt = 1 + SweepBackoffPolicy.delayTicks(streak: 1) = 1 + 2 = 3.
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [701: [10], 702: [10], 703: [10]],
            now: 10_000.0,
            axFetcher: { byPID in
                recordedBatches.append(byPID)
                return [:]
            }
        )
        XCTAssertEqual(recordedBatches.count, 1)
        XCTAssertEqual(Set(recordedBatches.values[0][100] ?? []), Set([701, 702]))
        XCTAssertEqual(recordedBatches.values[0][200], [703])

        // Tick 2: in backoff (retryAt == 3) -> must NOT call axFetcher.
        await resetLastUpdated()
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [701: [10], 702: [10], 703: [10]],
            now: 10_003.0,
            axFetcher: { byPID in
                recordedBatches.append(byPID)
                return [:]
            }
        )
        XCTAssertEqual(recordedBatches.count, 1, "Tick 2 must be skipped by backoff")

        // Tick 3: retryAt == 3 reached -> queried again; resolve w1, keep w2/w3 nil.
        // w1 clears backoff; w2/w3 advance to streak=2, retryAt = 3 + 4 = 7.
        await resetLastUpdated()
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [701: [10], 702: [10], 703: [10]],
            now: 10_006.0,
            axFetcher: { byPID in
                recordedBatches.append(byPID)
                var props = StateManager.AXWindowProperties()
                props.role = "AXWindow"
                props.subrole = "AXStandardWindow"
                return [701: props]
            }
        )
        XCTAssertEqual(recordedBatches.count, 2)
        let stateAfterTick3 = await sm.getState()
        XCTAssertEqual(stateAfterTick3.windows["701"]?.role, "AXWindow")
        let streaks = await sm._test_axNilRoleStreak
        XCTAssertNil(streaks[701], "Resolved window must clear backoff streak")
        XCTAssertEqual(streaks[702], 2)
        XCTAssertEqual(streaks[703], 2)

        // Ticks 4, 5, 6: all skipped (w1 has role, w2/w3 retryAt == 7).
        for tickOffset in 1...3 {
            await resetLastUpdated()
            await sm._test_applyPollResults(
                windowList,
                batchedSpaces: [701: [10], 702: [10], 703: [10]],
                now: 10_006.0 + Double(tickOffset * 3),
                axFetcher: { byPID in
                    recordedBatches.append(byPID)
                    return [:]
                }
            )
        }
        XCTAssertEqual(recordedBatches.count, 2, "Ticks 4..6 must be skipped by exponential backoff")

        // Tick 7: w2 and w3 queried again (w1 not included since role != nil).
        await resetLastUpdated()
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [701: [10], 702: [10], 703: [10]],
            now: 10_018.0,
            axFetcher: { byPID in
                recordedBatches.append(byPID)
                return [:]
            }
        )
        XCTAssertEqual(recordedBatches.count, 3)
        XCTAssertEqual(recordedBatches.values[2][100], [702])
        XCTAssertEqual(recordedBatches.values[2][200], [703])
    }

    // MARK: - PollGate Overlap Guard & Lock/Sleep Skip

    func testPollGateOverlapGuard() {
        let gate = PollGate()
        XCTAssertTrue(gate.tryBegin(), "First poll should acquire slot")
        XCTAssertTrue(gate.isInFlight)
        XCTAssertFalse(gate.tryBegin(), "Overlapping poll must be skipped while in-flight")

        gate.end()
        XCTAssertFalse(gate.isInFlight)
        XCTAssertTrue(gate.tryBegin(), "Next poll should acquire slot after previous ends")
        gate.end()
    }

    func testPollGateSkipsWhileScreenLockedOrSystemAsleep() {
        let gate = PollGate()

        gate.setScreenLocked(true)
        XCTAssertTrue(gate.isSuspended)
        XCTAssertFalse(gate.tryBegin(), "Poll must be skipped while screen is locked")

        gate.setScreenLocked(false)
        XCTAssertFalse(gate.isSuspended)
        XCTAssertTrue(gate.tryBegin(), "Poll must resume after screen unlock")
        gate.end()

        gate.setSystemAsleep(true)
        XCTAssertTrue(gate.isSuspended)
        XCTAssertFalse(gate.tryBegin(), "Poll must be skipped while system is asleep")

        gate.setSystemAsleep(false)
        XCTAssertFalse(gate.isSuspended)
        XCTAssertTrue(gate.tryBegin(), "Poll must resume after system wake")
        gate.end()

        // Safety net: unlock also clears asleep flag if systemWoke was missed.
        gate.setSystemAsleep(true)
        gate.setScreenLocked(true)
        gate.setScreenLocked(false)
        XCTAssertFalse(gate.isSuspended)
        XCTAssertTrue(gate.tryBegin())
        gate.end()
    }

    // MARK: - Stale isHidden Latch Clearing

    func testPollClearsStaleIsHiddenWhenWindowIsOnScreen() async {
        let sm = StateManager.shared
        await sm._test_resetPollState()

        var win = WindowState(id: 601)
        win.pid = 42
        win.role = "AXWindow"
        win.subrole = "AXStandardWindow"
        win.isHidden = true
        win.isMinimized = false
        await sm._test_setState(makeBaseState(pids: [42], windows: [win]))

        let windowList = [makeCGWindowInfo(wid: 601, pid: 42, isOnScreen: true)]
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [601: [10]],
            now: 10_000.0,
            axFetcher: { _ in [:] }
        )

        let updated = await sm.getState().windows["601"]
        XCTAssertEqual(updated?.isHidden, false, "On-screen non-minimized window must clear stale isHidden latch")
    }

    func testPollDoesNotHideOffScreenInactiveSpaceWindow() async {
        let sm = StateManager.shared
        await sm._test_resetPollState()

        var win = WindowState(id: 602)
        win.pid = 42
        win.role = "AXWindow"
        win.subrole = "AXStandardWindow"
        win.isHidden = false
        win.isMinimized = false
        await sm._test_setState(makeBaseState(pids: [42], windows: [win]))

        let windowList = [makeCGWindowInfo(wid: 602, pid: 42, isOnScreen: false)]
        await sm._test_applyPollResults(
            windowList,
            batchedSpaces: [602: [20]],
            now: 10_000.0,
            axFetcher: { _ in [:] }
        )

        let updated = await sm.getState().windows["602"]
        XCTAssertEqual(updated?.isHidden, false, "Off-screen inactive-space window must stay isHidden == false")
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    func increment() {
        lock.lock()
        _value += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
}

private final class LockedArray<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [T] = []

    func append(_ element: T) {
        lock.lock()
        storage.append(element)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    var values: [T] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
