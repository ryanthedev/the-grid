import XCTest
import CoreGraphics
@testable import GridServer

// Issue #55: a window chosen in the picker must be focused through the same
// path as every other focus command -- CommandExecutor -> GridCommandRouter
// -> executeAction { GridFocus } -- instead of calling WindowManipulator
// directly. These tests drive that real path (real executor, router,
// reconciler, GridFocus, GridState) with fakes at the existing ports, and
// record every port call into ONE log so the order is visible.

// Shared, ordered record of every port call made during a pick.
private final class PickEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func add(_ event: String) {
        lock.withLock { recorded.append(event) }
    }

    var events: [String] {
        lock.withLock { recorded }
    }
}

// WindowController port: records the focus call and the reconciler's
// suppression depth at the moment it is made.
private final class RecordingWindowController: WindowController, @unchecked Sendable {
    private let log: PickEventLog
    var focusResult = true
    var depthProbe: (() -> Int)?
    private(set) var depthAtFocus: [Int] = []

    init(log: PickEventLog) {
        self.log = log
    }

    func focusWindow(windowID: UInt32, pid: pid_t) async -> Bool {
        depthAtFocus.append(depthProbe?() ?? -1)
        log.add("focus:\(windowID)")
        return focusResult
    }

    func setWindowFrame(windowID: UInt32, pid: pid_t, frame: CGRect) async -> Bool {
        log.add("frame:\(windowID)")
        return true
    }

    func moveWindowToSpace(windowID: UInt32, spaceID: UInt64) -> Bool {
        log.add("move:\(windowID)")
        return true
    }
}

// FocusStateWriter port: what StateManager is told about the focus.
private final class RecordingFocusStateWriter: FocusStateWriter, @unchecked Sendable {
    private let log: PickEventLog

    init(log: PickEventLog) {
        self.log = log
    }

    func setFocusedWindow(_ windowID: UInt32) async {
        log.add("state.focused:\(windowID)")
    }

    func overrideActiveSpace(_ spaceID: UInt64) async {
        log.add("state.space:\(spaceID)")
    }
}

// BorderRendering port: which display's borders were synced, and for which
// focused window.
private final class RecordingBorderRenderer: BorderRendering, @unchecked Sendable {
    private let log: PickEventLog

    init(log: PickEventLog) {
        self.log = log
    }

    func setCellAssignments(
        _ assignments: [UInt32: String],
        forDisplay displayUUID: String,
        focusedWindowID: UInt32?,
        cellStackModes: [String: String],
        windowOrder: [String: [UInt32]]?,
        displayFrame: CGRect?,
        source: String,
        liveWids: [UInt32]?
    ) async {
        log.add("borders:\(displayUUID):\(focusedWindowID ?? 0)")
    }

    func updateFocus(newFocusedWindow: UInt32, displayUUID: String) async {}
    func handleWindowDestroyed(windowID: UInt32) async {}
    func handleWindowMoved(windowID: UInt32, newFrame: CGRect) async {}
    func handleDisplayDisconnected(displayUUID: String) async {}
}

final class PickerFocusRouteTests: XCTestCase {

    // Everything a test needs to drive a pick and inspect the result.
    private struct Harness {
        let log: PickEventLog
        let windowController: RecordingWindowController
        let gridState: GridState
        let gridFocus: GridFocus
        let reconciler: GridReconciler
        let executor: CommandExecutor
        // GridFocus and GridReconciler hold their ports weakly; the harness
        // keeps them (and the config) alive for the length of the test.
        let retained: [AnyObject]
    }

    private func makeDisplay(uuid: String, spaceID: UInt64, x: CGFloat) -> DisplayState {
        let frame = CGRect(x: x, y: 0, width: 1920, height: 1080)
        return DisplayState(
            uuid: uuid,
            currentSpaceID: spaceID,
            spaces: [spaceID],
            displayID: x == 0 ? 1 : 2,
            name: uuid,
            frame: frame,
            visibleFrame: frame,
            backingScaleFactor: 2.0,
            isMain: x == 0
        )
    }

    private func makeWindow(id: UInt32, spaceID: UInt64, frame: CGRect) -> WindowState {
        var window = WindowState(id: id)
        window.pid = 42
        window.spaces = [spaceID]
        window.role = "AXWindow"
        window.subrole = "AXStandardWindow"
        window.frame = frame
        return window
    }

    private func twoColumnLayout() -> GridLayoutYAML {
        GridLayoutYAML(
            id: "two-col",
            name: "Two Column",
            grid: GridGridYAML(columns: ["1fr", "1fr"], rows: ["1fr"]),
            cells: [
                GridCellYAML(id: "left", column: "1/2", row: "1/2"),
                GridCellYAML(id: "right", column: "2/3", row: "1/2"),
            ],
            cellModes: ["left": "tabs", "right": "tabs"]
        )
    }

    // Two displays. DISP-LEFT (space 10) is active and holds 101, 102, 103 in
    // its left cell with 101 focused. DISP-RIGHT (space 20) holds 201.
    private func makeHarness(
        mutate: (inout WindowManagerState) -> Void = { _ in }
    ) async -> Harness {
        var wmState = WindowManagerState()
        wmState.displays = [
            makeDisplay(uuid: "DISP-LEFT", spaceID: 10, x: 0),
            makeDisplay(uuid: "DISP-RIGHT", spaceID: 20, x: 1920),
        ]
        wmState.metadata.activeSpaceID = 10
        wmState.metadata.activeDisplayUUID = "DISP-LEFT"
        wmState.metadata.focusedWindowID = 101
        let leftFrame = CGRect(x: 0, y: 0, width: 960, height: 1080)
        for wid: UInt32 in [101, 102, 103] {
            wmState.windows[String(wid)] = makeWindow(id: wid, spaceID: 10, frame: leftFrame)
        }
        wmState.windows["201"] = makeWindow(
            id: 201,
            spaceID: 20,
            frame: CGRect(x: 1920, y: 0, width: 960, height: 1080)
        )
        mutate(&wmState)

        let gridState = GridState(storage: InMemoryGridStorage())
        await gridState.setCurrentLayout(spaceID: "10", layoutID: "two-col", layoutIndex: 0)
        await gridState.setWindowAssignments(spaceID: "10", assignments: ["left": [101, 102, 103], "right": []])
        await gridState.setFocus(spaceID: "10", cellID: "left", windowIndex: 0)
        await gridState.setCurrentLayout(spaceID: "20", layoutID: "two-col", layoutIndex: 0)
        await gridState.setWindowAssignments(spaceID: "20", assignments: ["left": [201], "right": []])
        await gridState.setFocus(spaceID: "20", cellID: "left", windowIndex: 0)

        let gridConfig = GridConfig()
        await MainActor.run {
            gridConfig._test_setLayouts([twoColumnLayout()])
        }

        let log = PickEventLog()
        let mockState = MockStateProvider(state: wmState)
        let windowController = RecordingWindowController(log: log)
        let focusStateWriter = RecordingFocusStateWriter(log: log)
        let borderRenderer = RecordingBorderRenderer(log: log)
        let gridFocus = GridFocus()
        let reconciler = GridReconciler()
        let windowManipulator = WindowManipulator(connectionID: 0)
        let router = GridCommandRouter(
            gridFocus: gridFocus,
            gridCellOps: GridCellOps(),
            gridWindowMove: GridWindowMove(),
            gridApply: GridApply(),
            gridResize: GridResize(),
            gridNudge: GridNudge(),
            gridState: gridState,
            gridConfig: gridConfig,
            stateManager: StateManager.shared,
            windowManipulator: windowManipulator,
            gridReconciler: reconciler,
            simpleBorderManager: SimpleBorderManager(connectionID: 0),
            gridRecorder: GridRecorder(gridState: gridState, gridConfig: gridConfig, stateManager: StateManager.shared),
            gridTerminalManager: GridTerminalManager(
                windowManipulator: windowManipulator,
                stateManager: StateManager.shared,
                gridReconciler: reconciler
            )
        )

        // The router wires the real StateManager and WindowManipulator. Swap
        // the ports for fakes: the window server is not available here.
        gridFocus.setup(
            gridState: gridState,
            gridConfig: gridConfig,
            stateProvider: mockState,
            windowController: windowController,
            focusStateWriter: focusStateWriter
        )
        gridFocus.warpCursor = { point in
            log.add("warp:\(Int(point.x)),\(Int(point.y))")
        }
        await reconciler._test_setup(
            stateProvider: mockState,
            gridState: gridState,
            gridConfig: gridConfig,
            borderRenderer: borderRenderer
        )
        reconciler._test_setWindowController(windowController)
        windowController.depthProbe = { reconciler._test_suppressionDepth }

        return Harness(
            log: log,
            windowController: windowController,
            gridState: gridState,
            gridFocus: gridFocus,
            reconciler: reconciler,
            executor: CommandExecutor(runner: router),
            retained: [router, mockState, focusStateWriter, borderRenderer, gridConfig]
        )
    }

    // Runs a pick the way PickerManager does: its own suppression session is
    // already open (it starts before the picker hides), the focus goes through
    // the command executor, and the session ends afterwards.
    private func pick(
        _ windowID: UInt32,
        warpMouse: Bool,
        in harness: Harness,
        onRefused: @escaping () async -> Void = {}
    ) async -> CommandResult {
        let token = harness.reconciler.beginAction(label: "picker.result")
        let executor = harness.executor
        let reconciler = harness.reconciler
        return await PickerFocusRoute.run(
            windowID: windowID,
            warpMouse: warpMouse,
            submit: { await executor.submit($0) },
            onRefused: onRefused,
            endSession: { reconciler.endAction(token, syncBorders: true) }
        )
    }

    // Suppression, one focus call, state record, active space override on the
    // other display, border sync of the TARGET space, then the mouse warp --
    // in that order, and all inside the suppressed action.
    func test_pick_on_other_display_follows_the_focus_command_path_in_order() async {
        let harness = await makeHarness()

        let result = await pick(201, warpMouse: true, in: harness)

        XCTAssertTrue(result.success, result.message)
        // The session's own end-of-action sync runs later in a detached task,
        // so only the part the focus command itself produced is ordered here.
        XCTAssertEqual(Array(harness.log.events.prefix(5)), [
            "focus:201",
            "state.focused:201",
            "state.space:20",
            "borders:DISP-RIGHT:201",
            "warp:2400,540",
        ])
        // Picker session (1) + the focus command's executeAction (2).
        XCTAssertEqual(harness.windowController.depthAtFocus, [2],
                       "the focus call must run inside the suppressed focus action")
        XCTAssertEqual(harness.reconciler._test_suppressionDepth, 0,
                       "suppression must be released once the pick is done")
        XCTAssertFalse(harness.log.events.contains("borders:DISP-LEFT:201"),
                       "borders for the picked window must not be synced on the source display")
    }

    // Same display, no --mouse: no override, no warp, borders synced where the
    // window is.
    func test_pick_on_active_display_without_mouse_flag_neither_overrides_nor_warps() async {
        let harness = await makeHarness()

        let result = await pick(102, warpMouse: false, in: harness)

        XCTAssertTrue(result.success, result.message)
        XCTAssertEqual(Array(harness.log.events.prefix(3)), [
            "focus:102",
            "state.focused:102",
            "borders:DISP-LEFT:102",
        ])
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("state.space:") })
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("warp:") })
    }

    // The cell's focus pointer and previous-window record follow the pick, so
    // `focus prev` cycles from the picked window, not from the old one.
    func test_pick_updates_previous_window_tracking_for_focus_prev() async throws {
        let harness = await makeHarness()

        let result = await pick(103, warpMouse: false, in: harness)
        XCTAssertTrue(result.success, result.message)

        let space = await harness.gridState.getSpaceReadOnly("10")
        let cell = try XCTUnwrap(space?.cells["left"])
        XCTAssertEqual(space?.focusedCell, "left")
        XCTAssertEqual(space?.focusedWindow, 2)
        XCTAssertEqual(cell.lastFocusedWid, 103)
        XCTAssertEqual(cell.prevFocusedWid, 101, "the window focused before the pick is the previous one")

        let previous = try await harness.gridFocus.cycleFocus(forward: false)
        XCTAssertEqual(previous, 102, "focus prev must step back from the picked window")
    }

    // A minimized window is refused before any focus call: nothing is raised,
    // no state is written, and the picker is told so it can restore focus.
    func test_minimized_pick_is_refused_and_leaves_state_untouched() async {
        let harness = await makeHarness { wmState in
            wmState.windows["103"]?.isMinimized = true
        }
        let refused = expectation(description: "picker told the pick was refused")

        let result = await pick(103, warpMouse: true, in: harness) {
            // The picker's suppression session must still be open here, so its
            // focus restore is covered too.
            XCTAssertEqual(harness.reconciler._test_suppressionDepth, 1)
            refused.fulfill()
        }

        await fulfillment(of: [refused], timeout: 1)
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.message.contains("minimized"), result.message)
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("focus:") })
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("state.") })
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("warp:") })
        let focused = await harness.gridState.getFocusedWindow(spaceID: "10")
        XCTAssertEqual(focused, 101, "grid focus must stay on the window focused before the pick")
        XCTAssertEqual(harness.reconciler._test_suppressionDepth, 0)
    }

    // Verification: a focus the port reports as failed commits nothing. The
    // port is called exactly once -- the verify-and-raise-again step lives
    // inside the port (WindowManipulator's steal check), and its policy allows
    // exactly one retry. GridFocus must not add a second raise on top (#7).
    func test_failed_focus_commits_nothing_and_the_single_retry_stays_in_the_port() async {
        let harness = await makeHarness()
        harness.windowController.focusResult = false

        let result = await pick(102, warpMouse: true, in: harness)

        XCTAssertFalse(result.success)
        XCTAssertEqual(harness.log.events.filter { $0.hasPrefix("focus:") }, ["focus:102"])
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("state.") })
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("warp:") })
        let focused = await harness.gridState.getFocusedWindow(spaceID: "10")
        XCTAssertEqual(focused, 101)

        XCTAssertTrue(FocusStealPolicy.shouldRetry(
            want: 102, got: 101, appIsFrontmost: true, isLatestRequest: true, retriesSoFar: 0))
        XCTAssertFalse(FocusStealPolicy.shouldRetry(
            want: 102, got: 101, appIsFrontmost: true, isLatestRequest: true, retriesSoFar: 1))
    }

    // The picker asks for the focus as an ordinary command, and a picker with
    // no command path refuses loudly instead of focusing behind the grid's back.
    func test_pick_is_submitted_as_a_focus_command() async {
        XCTAssertEqual(PickerFocusRoute.command(windowID: 201, warpMouse: true), "@focus window 201 --mouse")
        XCTAssertEqual(PickerFocusRoute.command(windowID: 201, warpMouse: false), "@focus window 201")

        var sessionEnded = false
        let result = await PickerFocusRoute.run(
            windowID: 201,
            warpMouse: false,
            submit: nil,
            onRefused: {},
            endSession: { sessionEnded = true }
        )
        XCTAssertFalse(result.success)
        XCTAssertTrue(sessionEnded, "the suppression session must end even when the pick cannot run")
    }
}
