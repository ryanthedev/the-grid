import XCTest
@testable import GridServer

// The AX lookup stub is @Sendable, so a test's counters can't be plain
// captured vars (an error in Swift 6 language mode). This box is shared
// safely between the stub and the test body.
private final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

// The adopt/prune loop (BUG A). Four kitty windows whose processes were alive
// but exposed zero AX windows cycled
//   validate.win.untracked -> reconcile.win.create -> ax.fail(not_in_list)
//   -> validate.win.prune(ax_orphan) -> repeat
// 154 times each over six days. Adoption answered from the cached
// WindowState.role, which latches at discovery and is re-queried only when nil;
// pruning answered from a live AX query. The two halves contradicted each other
// forever, and while a ghost sat in a cell it broke directional focus and
// failed layout placement.
//
// These pin the gate that makes both halves consult one oracle.
final class ZombieAdoptionLoopTests: XCTestCase {

    // Local copies of the WindowAdoptionIntegrationTests fixtures (private there).
    private func makeTileable(id: UInt32, pid: pid_t, space: UInt64, app: String) -> WindowState {
        var w = WindowState(id: id)
        w.pid = pid
        w.role = "AXWindow"
        w.subrole = "AXStandardWindow"
        w.hasCloseButton = true
        w.hasFullscreenButton = true
        w.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        w.spaces = [space]
        w.appName = app
        return w
    }

    private func makeDisplay(uuid: String, space: UInt64) -> DisplayState {
        var d = DisplayState(uuid: uuid, currentSpaceID: space, spaces: [space])
        d.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        d.visibleFrame = CGRect(x: 0, y: 25, width: 1920, height: 1055)
        return d
    }

    private func ghostState() -> WindowManagerState {
        var wmState = WindowManagerState()
        wmState.metadata.activeSpaceID = 100
        // Reads perfectly tileable from cache -- real role, real dimensions --
        // which is exactly why the old code kept re-adopting it.
        wmState.windows["1130"] = makeTileable(id: 1130, pid: 39899, space: 100, app: "kitty")
        wmState.displays = [makeDisplay(uuid: "display-1", space: 100)]
        wmState.spaces["100"] = SpaceState(id: 100, uuid: "u", type: "user", displayUUID: "display-1")
        wmState.applications["39899"] = ApplicationState._test_make(pid: 39899, name: "kitty")
        return wmState
    }

    // GridReconciler holds stateProvider weakly, so the mock must be returned
    // and kept alive by the caller or every handler bails on no_stateProvider.
    private func wire(
        _ wmState: WindowManagerState
    ) async -> (GridReconciler, GridState, MockStateProvider) {
        let gridState = GridState()
        await gridState._test_setLayout(spaceID: "100", layoutID: "two-col")
        await gridState._test_setCells(spaceID: "100", cellIDs: ["left", "right"])
        let mock = MockStateProvider(state: wmState)
        let reconciler = GridReconciler()
        await reconciler._test_setup(stateProvider: mock, gridState: gridState)
        return (reconciler, gridState, mock)
    }

    // The loop itself: a live process exposing no AX windows must not be
    // adopted, however tileable its cached properties look.
    func testGhostWindowIsNotAdoptedWhenAppExposesNoAXWindows() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        withExtendedLifetime(mock) {}
        await reconciler._test_setAXWindowIDs { _ in [] }   // alive, zero AX windows

        await reconciler._test_adoptUntrackedTileables()

        let space = await gridState.findSpaceContaining(windowID: 1130)
        XCTAssertNil(space, "a window absent from its app's live AX list must not be adopted")
    }

    // The pruner skips a pid it could not query; adoption must abstain on the
    // same unknown, or the two halves resume contradicting each other.
    func testUnreachableAppAdoptsNothingRatherThanGuessing() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        withExtendedLifetime(mock) {}
        await reconciler._test_setAXWindowIDs { _ in nil }  // busy/unreachable

        await reconciler._test_adoptUntrackedTileables()

        let space = await gridState.findSpaceContaining(windowID: 1130)
        XCTAssertNil(space, "unknown AX state must adopt nothing, not assume presence")
    }

    // Guard against over-correction: a real window still present over AX has to
    // keep being adopted, or the gate would break the feature it protects.
    func testLiveWindowIsStillAdopted() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        withExtendedLifetime(mock) {}
        await reconciler._test_setAXWindowIDs { pid in pid == 39899 ? [1130] : [] }

        await reconciler._test_adoptUntrackedTileables()

        let space = await gridState.findSpaceContaining(windowID: 1130)
        XCTAssertEqual(space, "100", "a window AX still exposes must be adopted as before")
    }

    // The sweep gate. sweep.unrejected wid:1130 at ts 1788835610 is what first
    // admitted the zombie into a cell, so this is the historically-proven entry
    // door -- it must stay shut for a window AX no longer exposes.
    func testRejectedSweepDoesNotUnrejectAGhost() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        withExtendedLifetime(mock) {}
        await gridState.rejectWindow(1130)
        await reconciler._test_setAXWindowIDs { _ in [] }   // alive, zero AX windows

        await reconciler._test_rejectedWindowSweep()

        let stillRejected = await gridState.isWindowRejected(1130)
        XCTAssertTrue(stillRejected, "a ghost must not be un-rejected by the sweep")
        let space = await gridState.findSpaceContaining(windowID: 1130)
        XCTAssertNil(space, "and must not reach a cell through that door")
    }

    // The same gate must still let a real window back in, or rejection becomes
    // a one-way trip for anything transiently unreachable.
    func testRejectedSweepStillRecoversALiveWindow() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        withExtendedLifetime(mock) {}
        await gridState.rejectWindow(1130)
        await reconciler._test_setAXWindowIDs { pid in pid == 39899 ? [1130] : [] }

        await reconciler._test_rejectedWindowSweep()

        let stillRejected = await gridState.isWindowRejected(1130)
        XCTAssertFalse(stillRejected, "AX exposes it again -- recovery must work")
        let space = await gridState.findSpaceContaining(windowID: 1130)
        XCTAssertEqual(space, "100", "and it returns to a cell")
    }

    // The third door: a move event re-evaluating a rejected window.
    func testMoveDoesNotUnrejectAGhost() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        withExtendedLifetime(mock) {}
        await gridState.rejectWindow(1130)
        await reconciler._test_setAXWindowIDs { _ in [] }

        await reconciler._test_handleWindowMovedUnreject(
            windowID: 1130,
            frame: CGRect(x: 0, y: 0, width: 800, height: 600)
        )

        let stillRejected = await gridState.isWindowRejected(1130)
        XCTAssertTrue(stillRejected, "a ghost must not be un-rejected by a move event")
    }

    // A skipped ghost is rejected, not merely passed over: adoption runs on
    // every action.end (peak 8/second), so leaving it a permanent candidate
    // means a blocking AX query per burst, forever.
    func testGhostLeavesCandidacyRatherThanBeingRequeriedForever() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        withExtendedLifetime(mock) {}
        let queries = LockedValue(0)
        await reconciler._test_setAXWindowIDs { _ in queries.value += 1; return [] }

        await reconciler._test_adoptUntrackedTileables()
        let afterFirst = queries.value
        await reconciler._test_adoptUntrackedTileables()

        let rejected = await gridState.isWindowRejected(1130)
        XCTAssertTrue(rejected, "ghost is rejected, not re-listed")
        XCTAssertEqual(queries.value, afterFirst, "second pass must not re-query the ghost's app")
    }

    // A ghost has no natural exit from rejectedWindows: SLS still reports its
    // bounds so it is never pruned as dead, and its cached role stays latched
    // tileable. Without backoff that is a blocking AX round trip and a log line
    // ~3x/second forever -- which would blow the log's rotation ceiling daily
    // and undo the whole point of preserving it.
    func testGhostFallsIntoBackoffRatherThanBeingQueriedEveryTick() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        withExtendedLifetime(mock) {}
        await gridState.rejectWindow(1130)
        let queries = LockedValue(0)
        await reconciler._test_setAXWindowIDs { _ in queries.value += 1; return [] }

        for _ in 0..<20 { await reconciler._test_rejectedWindowSweep() }

        XCTAssertLessThan(queries.value, 6, "backoff must throttle a persistent ghost")
        let rejected = await gridState.isWindowRejected(1130)
        XCTAssertTrue(rejected, "and it stays rejected throughout")
    }

    // Backoff must not become a one-way trip: a window that genuinely returns
    // has to be picked up once its delay elapses.
    func testBackoffStillRecoversAWindowThatComesBack() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        withExtendedLifetime(mock) {}
        await gridState.rejectWindow(1130)
        let present = LockedValue(false)
        await reconciler._test_setAXWindowIDs { _ in present.value ? [1130] : [] }

        for _ in 0..<3 { await reconciler._test_rejectedWindowSweep() }
        present.value = true
        // Run past the longest backoff delay.
        for _ in 0..<Int(SweepBackoffPolicy.maxDelayTicks + 2) {
            await reconciler._test_rejectedWindowSweep()
        }

        let rejected = await gridState.isWindowRejected(1130)
        XCTAssertFalse(rejected, "AX exposes it again -- backoff must still let it back in")
    }

    // Backoff grows and caps, so a long-lived ghost settles at ~one query per
    // 30s rather than compounding forever.
    func testBackoffGrowsAndCaps() {
        XCTAssertEqual(SweepBackoffPolicy.delayTicks(streak: 1), 2)
        XCTAssertEqual(SweepBackoffPolicy.delayTicks(streak: 3), 8)
        XCTAssertEqual(SweepBackoffPolicy.delayTicks(streak: 40), SweepBackoffPolicy.maxDelayTicks)
        XCTAssertEqual(SweepBackoffPolicy.delayTicks(streak: 99), SweepBackoffPolicy.maxDelayTicks)
    }

    // An ax_orphan prune is not a death: SkyLight still reports bounds and the
    // process is alive. Clearing the wid's rejection there made a pruned ghost
    // *more* adoptable next pass, which is what closed the loop.
    func testAXOrphanPruneKeepsTheRejectionFlag() async {
        let gridState = GridState()
        await gridState.rejectWindow(1130)

        await gridState.removeWindowFromAllSpaces(1130, forgetRejection: false)
        let stillRejected = await gridState.isWindowRejected(1130)
        XCTAssertTrue(stillRejected, "ax_orphan prune must not clear the rejection")

        // A genuine destroy still clears it -- the id can be reused.
        await gridState.removeWindowFromAllSpaces(1130)
        let clearedOnDestroy = await gridState.isWindowRejected(1130)
        XCTAssertFalse(clearedOnDestroy, "a real destroy must release the wid")
    }

    // vana: a floating Ghostty cycled validate.win.untracked -> not_standard
    // bail -> not_standard.expired 163 times in 8 hours, because each action.end
    // re-adopted it and restarted the grace. Once expired, adoption skips it.
    func testExpiredNotStandardWindowIsNotReadopted() async throws {
        var wmState = ghostState()
        // Modal: classifies as floating, not standard.
        wmState.windows["1130"]?.isModal = true
        let (reconciler, gridState, mock) = await wire(wmState)
        defer { withExtendedLifetime((gridState, mock)) {} }
        await reconciler._test_setAXWindowIDs { pid in pid == 39899 ? [1130] : [] }

        await reconciler._test_adoptUntrackedTileables()
        let graceStarted = await reconciler._test_notStandardGraceCount
        XCTAssertEqual(graceStarted, 1, "precondition: grace started")

        try await Task.sleep(for: .milliseconds(3200))
        await reconciler._test_notStandardGraceSweep()
        let graceExpired = await reconciler._test_notStandardGraceCount
        XCTAssertEqual(graceExpired, 0, "precondition: grace expired")

        await reconciler._test_adoptUntrackedTileables()
        let graceAfterReAdopt = await reconciler._test_notStandardGraceCount
        XCTAssertEqual(graceAfterReAdopt, 0,
            "an expired floating window must not restart the grace on every action")

        // It later becomes a normal window (e.g. the app is unhidden or a
        // rescan corrects it): adoption must take it again.
        mock.state.windows["1130"]?.isModal = false
        await reconciler._test_adoptUntrackedTileables()
        let space = await gridState.findSpaceContaining(windowID: 1130)
        XCTAssertEqual(space, "100", "a window that becomes standard is adopted")
    }

    // ska: adopted windows were assigned to a cell but left at their own size
    // until the user re-applied the layout. Adoption must place the cell.
    func testAdoptedWindowIsPlacedInItsCell() async {
        let (reconciler, gridState, mock) = await wire(ghostState())
        defer { withExtendedLifetime((gridState, mock)) {} }
        await reconciler._test_setAXWindowIDs { pid in pid == 39899 ? [1130] : [] }
        let gridApply = GridApply()
        var placed: [String] = []
        gridApply._test_applyCellLayoutHook = { spaceID, cellID in placed.append("\(spaceID)/\(cellID)") }
        reconciler._test_setGridApply(gridApply)

        await reconciler._test_adoptUntrackedTileables()

        let cell = await gridState.getWindowCell(windowID: 1130, inSpace: "100")
        XCTAssertNotNil(cell)
        XCTAssertEqual(placed, ["100/\(cell ?? "")"], "the adopted window's cell is laid out")
    }

    // A window on another display's desktop that has no layout must stay out of
    // the focused display's grid; with adoption laying cells out it would be
    // pulled across displays.
    func testWindowOnUnlaidOutSpaceIsNotBorrowedIntoFocusedSpace() async {
        var wmState = ghostState()
        wmState.windows["1130"]?.spaces = [200]
        wmState.displays.append(makeDisplay(uuid: "display-2", space: 200))
        wmState.spaces["200"] = SpaceState(id: 200, uuid: "v", type: "user", displayUUID: "display-2")
        let (reconciler, gridState, mock) = await wire(wmState)
        defer { withExtendedLifetime((gridState, mock)) {} }
        await reconciler._test_setAXWindowIDs { pid in pid == 39899 ? [1130] : [] }

        await reconciler._test_adoptUntrackedTileables()

        let space = await gridState.findSpaceContaining(windowID: 1130)
        XCTAssertNil(space)
    }
}
