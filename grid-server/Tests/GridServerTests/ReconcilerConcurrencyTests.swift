import XCTest
@testable import GridServer

/// GridReconciler is an actor whose synchronous entry points guard shared state
/// via an internal lock. EventRouter awaits each handler while letting the next
/// route() start, so events, sweeps, and commands arrive concurrently from
/// multiple tasks. These tests drive that parallelism; run them under
/// `swift test --sanitize=thread` to verify 0 data races.
final class ReconcilerConcurrencyTests: XCTestCase {

    private func makeReconciler() async -> (GridReconciler, MockStateProvider) {
        var wmState = WindowManagerState()
        var win = WindowState(id: 100)
        win.appName = "App"
        win.role = "AXWindow"
        win.subrole = "AXStandardWindow"
        win.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        wmState.windows["100"] = win
        wmState.spaces["1"] = SpaceState(id: 1, uuid: "u1", type: "user", displayUUID: "d1")

        let stateProvider = MockStateProvider(state: wmState)
        let gridState = GridState()
        await gridState._test_setLayout(spaceID: "1", layoutID: "test")
        await gridState._test_setCells(spaceID: "1", cellIDs: ["main"])
        await gridState._test_assignWindow(spaceID: "1", cellID: "main", windowID: 100)

        let reconciler = GridReconciler()
        await reconciler._test_setup(stateProvider: stateProvider, gridState: gridState)
        await reconciler._test_setAXWindowIDs { _ in [100] }
        return (reconciler, stateProvider)
    }

    // A burst of move events (any window drag) each reschedules the membership
    // sweep, cancelling and replacing the same Task reference from parallel
    // threads. A double release of that Task fits the ska heap-corruption crash.
    func test_parallel_window_moves_reschedule_membership_sweep_safely() async {
        let (reconciler, provider) = await makeReconciler()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask {
                    let frame = CGRect(x: Double(i), y: 0, width: 800, height: 600)
                    await reconciler._test_handle(.windowMoved(windowID: 100, frame: frame))
                }
            }
        }
        withExtendedLifetime(provider) {}
    }

    // Move commands fence windows while focus handling reads the fence and
    // commands await wake completion, all from different tasks.
    func test_parallel_fence_and_wake_access_is_safe() async {
        let (reconciler, provider) = await makeReconciler()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask {
                    let wid = UInt32(100 + i % 5)
                    reconciler.acquireFence(windowIDs: [wid], reason: "test")
                    _ = reconciler._test_isWindowFenced(wid)
                    await reconciler.awaitWakeCompletion()
                    reconciler.releaseFence(windowIDs: [wid])
                }
            }
        }
        for i in 0..<5 {
            XCTAssertFalse(reconciler._test_isWindowFenced(UInt32(100 + i)), "every acquire was released")
        }
        withExtendedLifetime(provider) {}
    }

    // Stress the production SIGABRT scenario: parallel handleWindowDestroyed,
    // rejectedWindowSweep, and handleWindowMoved mutating axAbsentStreak,
    // axAbsentRetryAt, subroleRequeryAttempts, lastAXAbsentSkipped, and
    // membershipSweepTask concurrently, alongside synchronous SyncState calls.
    func test_parallel_destroy_rejected_sweep_and_move_is_race_free() async {
        var wmState = WindowManagerState()
        wmState.metadata.activeSpaceID = 1
        wmState.spaces["1"] = SpaceState(id: 1, uuid: "u1", type: "user", displayUUID: "d1")
        var display = DisplayState(uuid: "d1", currentSpaceID: 1, spaces: [1])
        display.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        wmState.displays = [display]

        let windowIDs: [UInt32] = Array(200..<220)
        for (idx, wid) in windowIDs.enumerated() {
            var win = WindowState(id: wid)
            win.pid = pid_t(1000 + (idx % 4))
            win.appName = "StressApp"
            win.role = "AXWindow"
            // Mix standard and stale-subrole windows so both candidates and
            // staleSubrole branches execute inside rejectedWindowSweep().
            win.subrole = (idx % 3 == 0) ? "AXUnknown" : "AXStandardWindow"
            win.hasCloseButton = true
            win.hasFullscreenButton = true
            win.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            win.spaces = [1]
            wmState.windows[String(wid)] = win
            wmState.applications[String(win.pid)] = ApplicationState._test_make(
                pid: win.pid, name: "StressApp"
            )
        }

        let stateProvider = MockStateProvider(state: wmState)
        let gridState = GridState()
        await gridState._test_setLayout(spaceID: "1", layoutID: "test")
        await gridState._test_setCells(spaceID: "1", cellIDs: ["main"])
        for wid in windowIDs {
            await gridState.rejectWindow(wid)
        }

        let reconciler = GridReconciler()
        await reconciler._test_setup(stateProvider: stateProvider, gridState: gridState)
        // Return empty for even pids (drives axAbsentStreak / axAbsentRetryAt /
        // lastAXAbsentSkipped writes) and live ids for odd pids (drives unreject
        // + subroleRequeryAttempts paths).
        await reconciler._test_setAXWindowIDs { pid in
            if pid % 2 == 0 {
                return []
            }
            return Set(windowIDs)
        }

        await withTaskGroup(of: Void.self) { group in
            // Concurrent rejectedWindowSweep calls
            for _ in 0..<20 {
                group.addTask {
                    await reconciler._test_rejectedWindowSweep()
                }
            }
            // Concurrent windowDestroyed events on the same window IDs
            for i in 0..<40 {
                group.addTask {
                    let wid = windowIDs[i % windowIDs.count]
                    await reconciler._test_handle(.windowDestroyed(windowID: wid))
                }
            }
            // Concurrent windowMoved events (re-triggers unreject + AX lookup)
            for i in 0..<40 {
                group.addTask {
                    let wid = windowIDs[i % windowIDs.count]
                    let frame = CGRect(x: Double(i), y: 0, width: 800, height: 600)
                    await reconciler._test_handle(.windowMoved(windowID: wid, frame: frame))
                }
            }
            // Concurrent synchronous entry points
            for i in 0..<20 {
                group.addTask {
                    let wid = windowIDs[i % windowIDs.count]
                    reconciler.noteCrossSpaceMove(wid)
                    let token = reconciler.beginAction(label: "stress.\(i)")
                    reconciler.endAction(token, syncBorders: false)
                }
            }
        }

        XCTAssertEqual(reconciler._test_suppressionDepth, 0, "all stress actions balanced")
        withExtendedLifetime((stateProvider, gridState)) {}
    }

    // Verify all three AX oracle call sites (rejectedWindowSweep,
    // adoptUntrackedTileables, handleWindowMoved) run on the dedicated utility
    // DispatchQueue rather than blocking the Swift cooperative thread pool.
    func test_ax_oracle_lookup_runs_off_cooperative_pool() async {
        var wmState = WindowManagerState()
        wmState.metadata.activeSpaceID = 1
        wmState.spaces["1"] = SpaceState(id: 1, uuid: "u1", type: "user", displayUUID: "d1")
        var display = DisplayState(uuid: "d1", currentSpaceID: 1, spaces: [1])
        display.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        wmState.displays = [display]

        var win = WindowState(id: 300)
        win.pid = 777
        win.appName = "OracleApp"
        win.role = "AXWindow"
        win.subrole = "AXStandardWindow"
        win.hasCloseButton = true
        win.hasFullscreenButton = true
        win.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        win.spaces = [1]
        wmState.windows["300"] = win
        wmState.applications["777"] = ApplicationState._test_make(pid: 777, name: "OracleApp")

        let stateProvider = MockStateProvider(state: wmState)
        let gridState = GridState()
        await gridState._test_setLayout(spaceID: "1", layoutID: "test")
        await gridState._test_setCells(spaceID: "1", cellIDs: ["main"])

        let reconciler = GridReconciler()
        await reconciler._test_setup(stateProvider: stateProvider, gridState: gridState)

        final class LockedLabels: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ value: String) { lock.withLock { items.append(value) } }
            func snapshot() -> [String] { lock.withLock { items } }
        }
        let observed = LockedLabels()
        await reconciler._test_setAXWindowIDs { _ in
            let label = String(cString: __dispatch_queue_get_label(nil))
            observed.append(label)
            return []
        }

        // 1. adoptUntrackedTileables
        await reconciler._test_adoptUntrackedTileables()
        // 2. rejectedWindowSweep (window 300 is now rejected after step 1)
        await reconciler._test_rejectedWindowSweep()
        // 3. handleWindowMoved (window 300 is still rejected)
        await reconciler._test_handleWindowMovedUnreject(
            windowID: 300,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600)
        )

        let labels = observed.snapshot()
        XCTAssertEqual(labels.count, 3, "all three AX oracle paths should have executed")
        for label in labels {
            XCTAssertEqual(
                label,
                "com.thegrid.reconciler.ax",
                "AXWindowOracle lookup must run on the dedicated utility DispatchQueue, not the cooperative pool"
            )
        }
        withExtendedLifetime((stateProvider, gridState)) {}
    }

    // Verify axQueue is concurrent and multi-PID sweeps do not head-of-line
    // block: PID 1 blocks until PID 2 starts executing on axQueue. On a serial
    // queue or sequential loop, PID 2 could never start until PID 1 returned.
    func test_ax_queue_does_not_head_of_line_block_across_pids() async {
        var wmState = WindowManagerState()
        wmState.metadata.activeSpaceID = 1
        wmState.spaces["1"] = SpaceState(id: 1, uuid: "u1", type: "user", displayUUID: "d1")
        var display = DisplayState(uuid: "d1", currentSpaceID: 1, spaces: [1])
        display.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        wmState.displays = [display]

        for (wid, pid) in [(UInt32(401), pid_t(1001)), (UInt32(402), pid_t(1002))] {
            var win = WindowState(id: wid)
            win.pid = pid
            win.appName = "App\(pid)"
            win.role = "AXWindow"
            win.subrole = "AXStandardWindow"
            win.hasCloseButton = true
            win.hasFullscreenButton = true
            win.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            win.spaces = [1]
            wmState.windows[String(wid)] = win
            wmState.applications[String(pid)] = ApplicationState._test_make(pid: pid, name: "App\(pid)")
        }

        let stateProvider = MockStateProvider(state: wmState)
        let gridState = GridState()
        await gridState._test_setLayout(spaceID: "1", layoutID: "test")
        await gridState._test_setCells(spaceID: "1", cellIDs: ["main"])
        await gridState.rejectWindow(401)
        await gridState.rejectWindow(402)

        let reconciler = GridReconciler()
        await reconciler._test_setup(stateProvider: stateProvider, gridState: gridState)

        let secondStarted = DispatchSemaphore(value: 0)
        final class OverlapFlag: @unchecked Sendable {
            private let lock = NSLock()
            var overlapped = false
            func mark() { lock.withLock { overlapped = true } }
            func value() -> Bool { lock.withLock { overlapped } }
        }
        let overlap = OverlapFlag()

        await reconciler._test_setAXWindowIDs { pid in
            if pid == 1001 {
                if secondStarted.wait(timeout: .now() + 2.0) == .success {
                    overlap.mark()
                }
                return []
            } else {
                secondStarted.signal()
                return []
            }
        }

        await reconciler._test_rejectedWindowSweep()

        XCTAssertTrue(
            overlap.value(),
            "PID 1002 must execute concurrently on axQueue while PID 1001 is blocked"
        )
        withExtendedLifetime((stateProvider, gridState)) {}
    }

    // Verify actor reentrancy guard: if a window is destroyed while
    // rejectedWindowSweep is suspended in queryAXWindowIDs, resuming must NOT
    // repopulate axAbsentStreak, axAbsentRetryAt, or lastAXAbsentSkipped, nor
    // re-adopt the destroyed window.
    func test_window_destroyed_during_ax_suspension_does_not_leak_bookkeeping() async {
        var wmState = WindowManagerState()
        wmState.metadata.activeSpaceID = 1
        wmState.spaces["1"] = SpaceState(id: 1, uuid: "u1", type: "user", displayUUID: "d1")
        var display = DisplayState(uuid: "d1", currentSpaceID: 1, spaces: [1])
        display.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        wmState.displays = [display]

        var win = WindowState(id: 500)
        win.pid = 2001
        win.appName = "EphemeralApp"
        win.role = "AXWindow"
        win.subrole = "AXStandardWindow"
        win.hasCloseButton = true
        win.hasFullscreenButton = true
        win.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        win.spaces = [1]
        wmState.windows["500"] = win
        wmState.applications["2001"] = ApplicationState._test_make(pid: 2001, name: "EphemeralApp")

        let stateProvider = MockStateProvider(state: wmState)
        let gridState = GridState()
        await gridState._test_setLayout(spaceID: "1", layoutID: "test")
        await gridState._test_setCells(spaceID: "1", cellIDs: ["main"])
        await gridState.rejectWindow(500)

        let reconciler = GridReconciler()
        await reconciler._test_setup(stateProvider: stateProvider, gridState: gridState)

        let inAX = DispatchSemaphore(value: 0)
        let releaseAX = DispatchSemaphore(value: 0)
        await reconciler._test_setAXWindowIDs { _ in
            inAX.signal()
            _ = releaseAX.wait(timeout: .now() + 2.0)
            // Absent from AX: without the post-suspension re-check this would
            // write to axAbsentStreak, axAbsentRetryAt, and lastAXAbsentSkipped.
            return []
        }

        let sweepTask = Task {
            await reconciler._test_rejectedWindowSweep()
        }

        // Wait until rejectedWindowSweep is suspended inside queryAXWindowIDs.
        XCTAssertEqual(inAX.wait(timeout: .now() + 2.0), .success)

        // Destroy the window while the sweep is suspended.
        await reconciler._test_handle(.windowDestroyed(windowID: 500))

        // Allow the AX lookup to finish and the sweep to resume.
        releaseAX.signal()
        await sweepTask.value

        let counts = await reconciler._test_axBookkeepingCounts()
        XCTAssertEqual(counts.axAbsentStreak, 0, "destroyed window must not repopulate axAbsentStreak")
        XCTAssertEqual(counts.axAbsentRetryAt, 0, "destroyed window must not repopulate axAbsentRetryAt")
        XCTAssertEqual(counts.lastAXAbsentSkipped, 0, "destroyed window must not repopulate lastAXAbsentSkipped")
        XCTAssertEqual(counts.subroleAttempts, 0, "destroyed window must not repopulate subroleRequeryAttempts")
        let stillRejected = await gridState.isWindowRejected(500)
        XCTAssertFalse(stillRejected, "destroyed window must stay unrejected")
        let assignedSpace = await gridState.findSpaceContaining(windowID: 500)
        XCTAssertNil(assignedSpace, "destroyed window must not be assigned to a cell")
        withExtendedLifetime((stateProvider, gridState)) {}
    }

    // Verify handleWindowMoved also re-checks after queryAXWindowIDs suspension
    // and does not unreject or assign a window that was destroyed mid-flight.
    func test_window_destroyed_during_move_ax_suspension_is_not_adopted() async {
        var wmState = WindowManagerState()
        wmState.metadata.activeSpaceID = 1
        wmState.spaces["1"] = SpaceState(id: 1, uuid: "u1", type: "user", displayUUID: "d1")
        var display = DisplayState(uuid: "d1", currentSpaceID: 1, spaces: [1])
        display.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        wmState.displays = [display]

        var win = WindowState(id: 501)
        win.pid = 2002
        win.appName = "EphemeralApp"
        win.role = "AXWindow"
        win.subrole = "AXStandardWindow"
        win.hasCloseButton = true
        win.hasFullscreenButton = true
        win.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        win.spaces = [1]
        wmState.windows["501"] = win
        wmState.applications["2002"] = ApplicationState._test_make(pid: 2002, name: "EphemeralApp")

        let stateProvider = MockStateProvider(state: wmState)
        let gridState = GridState()
        await gridState._test_setLayout(spaceID: "1", layoutID: "test")
        await gridState._test_setCells(spaceID: "1", cellIDs: ["main"])
        await gridState.rejectWindow(501)

        let reconciler = GridReconciler()
        await reconciler._test_setup(stateProvider: stateProvider, gridState: gridState)

        let inAX = DispatchSemaphore(value: 0)
        let releaseAX = DispatchSemaphore(value: 0)
        await reconciler._test_setAXWindowIDs { _ in
            inAX.signal()
            _ = releaseAX.wait(timeout: .now() + 2.0)
            return [501]
        }

        let moveTask = Task {
            await reconciler._test_handleWindowMovedUnreject(
                windowID: 501,
                frame: CGRect(x: 0, y: 0, width: 800, height: 600)
            )
        }

        XCTAssertEqual(inAX.wait(timeout: .now() + 2.0), .success)
        await reconciler._test_handle(.windowDestroyed(windowID: 501))
        releaseAX.signal()
        await moveTask.value

        let assignedSpace = await gridState.findSpaceContaining(windowID: 501)
        XCTAssertNil(assignedSpace, "window destroyed during move AX suspension must not be adopted")
        withExtendedLifetime((stateProvider, gridState)) {}
    }
}
