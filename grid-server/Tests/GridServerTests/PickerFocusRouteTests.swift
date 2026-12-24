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
    // What the port reports for one window, when not plain success/failure.
    var raiseResults: [UInt32: FocusRaiseResult] = [:]
    var depthProbe: (() -> Int)?
    private(set) var depthAtFocus: [Int] = []
    // Runs while a focus call is in flight: after it was issued, before the
    // port returns. What the call returns was decided before this runs.
    var duringFocus: ((UInt32) async -> Void)?

    init(log: PickEventLog) {
        self.log = log
    }

    func focusWindow(windowID: UInt32, pid: pid_t) async -> Bool {
        await issueFocus(windowID: windowID, pid: pid) == .confirmed
    }

    func issueFocus(windowID: UInt32, pid: pid_t) async -> FocusRaiseResult {
        depthAtFocus.append(depthProbe?() ?? -1)
        log.add("focus:\(windowID)")
        let result = raiseResults[windowID] ?? (focusResult ? .confirmed : .notIssued)
        await duringFocus?(windowID)
        return result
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

// FocusStateWriter port: what StateManager is told about the focus. Like
// StateManager, it applies each write to the state the readers see, so a
// later read of the active space and display (the border sync at the end of
// an action) sees what the focus command wrote.
private final class RecordingFocusStateWriter: FocusStateWriter, @unchecked Sendable {
    private let log: PickEventLog
    private let stateProvider: MockStateProvider?

    init(log: PickEventLog, stateProvider: MockStateProvider? = nil) {
        self.log = log
        self.stateProvider = stateProvider
    }

    // Mirrors StateManager.setFocusedWindow: focused window, the display its
    // frame is on, and its first space.
    func setFocusedWindow(_ windowID: UInt32) async {
        log.add("state.focused:\(windowID)")
        guard let stateProvider else { return }
        var state = stateProvider.state
        state.metadata.focusedWindowID = windowID
        if let window = state.windows[String(windowID)] {
            if let display = state.displays.first(where: { $0.frame?.contains(window.frame.origin) == true }) {
                state.metadata.activeDisplayUUID = display.uuid
            }
            if let space = window.spaces.first {
                state.metadata.activeSpaceID = space
            }
        }
        stateProvider.state = state
    }

    // Mirrors StateManager.overrideActiveSpace.
    func overrideActiveSpace(_ spaceID: UInt64) async {
        log.add("state.space:\(spaceID)")
        guard let stateProvider else { return }
        var state = stateProvider.state
        state.metadata.activeSpaceID = spaceID
        stateProvider.state = state
    }

    // Mirrors StateManager.setSpaceRestoreTarget.
    func setSpaceRestoreTarget(spaceID: UInt64, windowID: UInt32?) async -> UInt32? {
        log.add("state.restore:\(spaceID):\(windowID ?? 0)")
        guard let stateProvider else { return nil }
        var state = stateProvider.state
        let replaced = state.spaces[String(spaceID)]?.lastFocusedWindowID
        state.spaces[String(spaceID)]?.lastFocusedWindowID = windowID
        stateProvider.state = state
        return replaced
    }
}

// The waiting focus's timer: holds each retry until the test runs it.
private final class RetryQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [(delay: CFAbsoluteTime, retry: @Sendable () async -> Void)] = []
    private var scheduledDelays: [CFAbsoluteTime] = []

    func add(delay: CFAbsoluteTime, retry: @escaping @Sendable () async -> Void) {
        lock.withLock {
            waiting.append((delay, retry))
            scheduledDelays.append(delay)
        }
    }

    var count: Int { lock.withLock { waiting.count } }
    // Every delay ever asked for, in order.
    var delays: [CFAbsoluteTime] { lock.withLock { scheduledDelays } }

    // Removes the oldest waiting retry and returns it with its delay.
    func takeNext() -> (delay: CFAbsoluteTime, retry: @Sendable () async -> Void)? {
        lock.withLock { waiting.isEmpty ? nil : waiting.removeFirst() }
    }
}

// The waiting focus's clock: real time plus what the test adds.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var added: CFAbsoluteTime = 0
    func advance(by seconds: CFAbsoluteTime) { lock.withLock { added += seconds } }
    var now: CFAbsoluteTime { CFAbsoluteTimeGetCurrent() + lock.withLock { added } }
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
        let stateProvider: MockStateProvider
        let gridState: GridState
        let gridFocus: GridFocus
        let reconciler: GridReconciler
        let executor: CommandExecutor
        let retries: RetryQueue
        let clock: TestClock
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
    // DISP-LEFT also has space 30, which is not showing; it holds 300 (focused
    // there) and 301. Window 401 is on space 10 but floats outside the grid.
    private func makeHarness(
        mutate: (inout WindowManagerState) -> Void = { _ in }
    ) async -> Harness {
        var wmState = WindowManagerState()
        wmState.displays = [
            makeDisplay(uuid: "DISP-LEFT", spaceID: 10, x: 0),
            makeDisplay(uuid: "DISP-RIGHT", spaceID: 20, x: 1920),
        ]
        wmState.displays[0].spaces = [10, 30]
        // Space 30 gives focus back to 300 when it is shown.
        var space30 = SpaceState(id: 30, uuid: "SPACE-30", type: "user", displayUUID: "DISP-LEFT")
        space30.lastFocusedWindowID = 300
        wmState.spaces["30"] = space30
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
        for wid: UInt32 in [300, 301] {
            wmState.windows[String(wid)] = makeWindow(id: wid, spaceID: 30, frame: leftFrame)
        }
        wmState.windows["401"] = makeWindow(
            id: 401,
            spaceID: 10,
            frame: CGRect(x: 200, y: 100, width: 400, height: 300)
        )
        // Not a standard window, so the grid never adopts it into a cell.
        wmState.windows["401"]?.subrole = "AXFloatingWindow"
        mutate(&wmState)

        let gridState = GridState(storage: InMemoryGridStorage())
        await gridState.setCurrentLayout(spaceID: "30", layoutID: "two-col", layoutIndex: 0)
        await gridState.setWindowAssignments(spaceID: "30", assignments: ["left": [300, 301], "right": []])
        await gridState.setFocus(spaceID: "30", cellID: "left", windowIndex: 0)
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
        let focusStateWriter = RecordingFocusStateWriter(log: log, stateProvider: mockState)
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
        let retries = RetryQueue()
        let clock = TestClock()
        gridFocus.scheduleConfirmRetry = { delay, retry in retries.add(delay: delay, retry: retry) }
        gridFocus.currentTime = { clock.now }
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
            stateProvider: mockState,
            gridState: gridState,
            gridFocus: gridFocus,
            reconciler: reconciler,
            executor: CommandExecutor(runner: router),
            retries: retries,
            clock: clock,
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

    // Waits for work the pick leaves running in a detached task (the border
    // sync at the end of the picker's session).
    private func waitFor(
        _ what: String,
        in harness: Harness,
        _ condition: ([String]) -> Bool
    ) async {
        // The bound only ends a hang; no test depends on it elapsing.
        for _ in 0..<3000 {
            if condition(harness.log.events) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what); events: \(harness.log.events)")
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

        // The picker's session ends after the focus command and syncs borders
        // for the active space. That sync must land on the target display too:
        // every border sync this pick causes, from the focus command and from
        // the end of the session, is for DISP-RIGHT. A sync of the source
        // display -- by the focus command, or by a session end that still sees
        // space 10 as active -- shows up here as a "borders:DISP-LEFT:" event.
        await waitFor("the end-of-session border sync", in: harness) { events in
            events.filter { $0.hasPrefix("borders:") }.count >= 2
        }
        let borderSyncs = harness.log.events.filter { $0.hasPrefix("borders:") }
        XCTAssertEqual(Set(borderSyncs), ["borders:DISP-RIGHT:201"],
                       "no border sync caused by the pick may target the source display")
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
        let refused = PickEventLog()

        let result = await pick(103, warpMouse: true, in: harness) {
            // The picker's suppression session must still be open here, so its
            // focus restore is covered too.
            refused.add("refused at depth \(harness.reconciler._test_suppressionDepth)")
        }

        XCTAssertEqual(refused.events, ["refused at depth 1"],
                       "the picker is told once, while its session is still open")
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
        XCTAssertEqual(result.failure, .refused, "nothing was issued, so this is a refusal")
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

    // A window on a space that is not showing, whose app does not list it in
    // kAXWindows there (kitty): the front-process switch is issued but nothing
    // can be confirmed yet. The pick is not a failure and nothing is put back;
    // nothing is committed either, until the space is showing. Then the focus
    // runs again -- now verifiable -- and commits state, borders and mouse.
    func test_pick_on_space_not_showing_stands_and_commits_after_the_space_switch() async throws {
        let harness = await makeHarness()
        harness.windowController.raiseResults[301] = .unconfirmed
        // onRefused runs, if at all, before the pick returns.
        let refused = PickEventLog()

        let result = await pick(301, warpMouse: true, in: harness) {
            refused.add("refused")
        }

        XCTAssertEqual(refused.events, [], "the picker must not be told the pick was refused")
        XCTAssertTrue(result.success, "the pick must not be reported as failed: \(result.message)")
        XCTAssertNil(result.failure)
        XCTAssertEqual(harness.log.events.filter { !$0.hasPrefix("borders:") },
                       ["state.restore:30:301", "focus:301"],
                       "one raise, and no focus state or mouse until the space is showing")
        var focusedOnSpace30 = await harness.gridState.getFocusedWindow(spaceID: "30")
        XCTAssertEqual(focusedOnSpace30, 300, "grid focus is not committed before the switch")
        XCTAssertTrue(harness.gridFocus.hasPendingFocus(forSpace: "30"))

        // The picker's session has ended; its border sync runs in a detached
        // task. Let it land before the switch, so it cannot fall between the
        // events of the confirming focus that are ordered below.
        await waitFor("the end-of-session border sync", in: harness) { events in
            events.contains { $0.hasPrefix("borders:") }
        }
        XCTAssertEqual(harness.log.events, ["state.restore:30:301", "focus:301", "borders:DISP-LEFT:101"],
                       "before the switch the borders still show the source space's focus")

        // macOS finishes the switch: space 30 is showing on DISP-LEFT, the app
        // lists the window, and the reconciler gets the space-activated event.
        var state = harness.stateProvider.state
        state.displays[0].currentSpaceID = 30
        state.metadata.activeSpaceID = 30
        harness.stateProvider.state = state
        harness.windowController.raiseResults[301] = nil
        let eventsBefore = harness.log.events.count
        try await harness.reconciler.handle(
            .spaceActivated(spaceID: "30", displayUUID: "DISP-LEFT"),
            context: EventContext(source: .manual(reason: "test"))
        )

        XCTAssertEqual(harness.retries.count, 0, "a confirmed focus leaves no retry behind")
        XCTAssertEqual(Array(harness.log.events.dropFirst(eventsBefore).prefix(4)), [
            "focus:301",
            "state.focused:301",
            "borders:DISP-LEFT:301",
            "warp:480,540",
        ])
        focusedOnSpace30 = await harness.gridState.getFocusedWindow(spaceID: "30")
        XCTAssertEqual(focusedOnSpace30, 301, "grid focus is committed once the space is showing")
        XCTAssertFalse(harness.gridFocus.hasPendingFocus(forSpace: "30"))
        XCTAssertEqual(harness.windowController.depthAtFocus.last, 1,
                       "the confirming focus runs inside a suppressed action")
        XCTAssertEqual(harness.reconciler._test_suppressionDepth, 0)
    }

    // A switch that never came must not let a much later visit to that space
    // pull focus to the window.
    func test_pending_space_focus_expires() async {
        let harness = await makeHarness()
        harness.windowController.raiseResults[301] = .unconfirmed
        _ = await pick(301, warpMouse: false, in: harness)
        harness.windowController.raiseResults[301] = nil

        let late = CFAbsoluteTimeGetCurrent() + GridFocus.pendingSpaceFocusTimeout + 1
        let confirmed = await harness.gridFocus.confirmPendingFocus(spaceID: "30", now: late)

        XCTAssertFalse(confirmed)
        XCTAssertEqual(harness.log.events.filter { $0.hasPrefix("focus:") }, ["focus:301"],
                       "an expired pending focus must not raise the window")
        XCTAssertFalse(harness.gridFocus.hasPendingFocus(forSpace: "30"))
    }

    // On a space that IS showing, a raise that could not be confirmed is
    // reported as its own kind of failure. Nothing is committed, and the
    // picker is not told to put focus back -- that would undo the pick.
    func test_unconfirmed_raise_on_showing_space_is_not_a_refusal() async {
        let harness = await makeHarness()
        harness.windowController.raiseResults[102] = .unconfirmed
        // onRefused runs, if at all, before the pick returns.
        let refused = PickEventLog()

        let result = await pick(102, warpMouse: true, in: harness) {
            refused.add("refused")
        }

        XCTAssertEqual(refused.events, [], "the picker must not be told the pick was refused")
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.failure, .unconfirmed)
        XCTAssertEqual(harness.log.events.filter { $0.hasPrefix("focus:") }, ["focus:102"])
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("state.") })
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("warp:") })
        XCTAssertFalse(harness.gridFocus.hasPendingFocus(forSpace: "10"))
        let focused = await harness.gridState.getFocusedWindow(spaceID: "10")
        XCTAssertEqual(focused, 101)
    }

    // A floating window is not in any cell. It is still focused, recorded and
    // warped to, and its space's borders are synced; the grid's own cell focus
    // is left alone. Borders are drawn for grid windows only, so that sync
    // names the cell's focused window (101) -- the same end state as when the
    // OS reports a floating window focused (handleFocusChanged).
    func test_pick_of_floating_window_outside_the_grid() async {
        let harness = await makeHarness()

        let result = await pick(401, warpMouse: true, in: harness)

        XCTAssertTrue(result.success, result.message)
        XCTAssertEqual(Array(harness.log.events.prefix(4)), [
            "focus:401",
            "state.focused:401",
            "borders:DISP-LEFT:101",
            "warp:400,250",
        ])
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("state.space:") })
        let space = await harness.gridState.getSpaceReadOnly("10")
        XCTAssertEqual(space?.focusedCell, "left")
        XCTAssertEqual(space?.focusedWindow, 0, "the cell focus pointer must not move to a window outside the grid")
        XCTAssertEqual(space?.cells["left"]?.lastFocusedWid, 101)
    }

    // macOS finishes the switch to space 30 on DISP-LEFT.
    private func showSpace30(in harness: Harness) {
        var state = harness.stateProvider.state
        state.displays[0].currentSpaceID = 30
        state.metadata.activeSpaceID = 30
        harness.stateProvider.state = state
    }

    private func space30Activated(in harness: Harness) async throws {
        try await harness.reconciler.handle(
            .spaceActivated(spaceID: "30", displayUUID: "DISP-LEFT"),
            context: EventContext(source: .manual(reason: "test"))
        )
    }

    private func focusCalls(_ windowID: UInt32, in harness: Harness) -> Int {
        harness.log.events.filter { $0 == "focus:\(windowID)" }.count
    }

    // The app does not list its window yet when the space arrives, so the
    // confirm fails. The space must still give focus to the picked window, not
    // to its old one (StateManager raises the space's restore target right
    // after the space event), and the pick is committed as soon as the app
    // lists the window.
    func test_failed_confirm_keeps_the_pick_and_commits_when_the_app_lists_the_window() async throws {
        let harness = await makeHarness()
        harness.windowController.raiseResults[301] = .unconfirmed

        let result = await pick(301, warpMouse: true, in: harness)
        XCTAssertTrue(result.success, result.message)
        XCTAssertEqual(Array(harness.log.events.prefix(2)), ["state.restore:30:301", "focus:301"],
                       "the picked window becomes the space's restore target before the switch is issued")
        await waitFor("the end-of-session border sync", in: harness) { events in
            events.contains { $0.hasPrefix("borders:") }
        }

        showSpace30(in: harness)
        try await space30Activated(in: harness)

        XCTAssertEqual(focusCalls(301, in: harness), 2, "the confirm raised once")
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("state.focused:") },
                       "a confirm that failed commits nothing")
        XCTAssertEqual(harness.stateProvider.state.spaces["30"]?.lastFocusedWindowID, 301,
                       "the space must restore the picked window, not its old one")
        XCTAssertTrue(harness.gridFocus.hasPendingFocus(forSpace: "30"), "the pick is still waiting")
        XCTAssertEqual(harness.retries.count, 1, "exactly one retry is scheduled")

        // A moment later the app lists the window.
        harness.windowController.raiseResults[301] = nil
        let retry = try XCTUnwrap(harness.retries.takeNext())
        harness.clock.advance(by: retry.delay)
        let eventsBefore = harness.log.events.count
        await retry.retry()

        XCTAssertEqual(Array(harness.log.events.dropFirst(eventsBefore).prefix(4)), [
            "focus:301",
            "state.focused:301",
            "borders:DISP-LEFT:301",
            "warp:480,540",
        ])
        let focusedOnSpace30 = await harness.gridState.getFocusedWindow(spaceID: "30")
        XCTAssertEqual(focusedOnSpace30, 301)
        XCTAssertFalse(harness.gridFocus.hasPendingFocus(forSpace: "30"))
        XCTAssertEqual(harness.retries.count, 0, "a committed pick schedules nothing more")
        XCTAssertEqual(harness.reconciler._test_suppressionDepth, 0)
    }

    // The app never lists the window: the retries end inside the limit and the
    // waiting focus is dropped. Nothing polls after that.
    func test_confirm_retries_end_at_the_limit() async throws {
        let harness = await makeHarness()
        harness.windowController.raiseResults[301] = .unconfirmed
        _ = await pick(301, warpMouse: false, in: harness)
        showSpace30(in: harness)
        try await space30Activated(in: harness)
        XCTAssertEqual(harness.retries.count, 1)

        var rounds = 0
        while let retry = harness.retries.takeNext() {
            rounds += 1
            if rounds > 50 {
                XCTFail("the confirm keeps retrying")
                break
            }
            harness.clock.advance(by: retry.delay)
            await retry.retry()
            XCTAssertLessThanOrEqual(harness.retries.count, 1, "never more than one retry waiting")
        }

        XCTAssertGreaterThan(rounds, 1, "the confirm is retried more than once")
        XCTAssertLessThanOrEqual(harness.retries.delays.reduce(0, +), GridFocus.pendingSpaceFocusTimeout,
                                 "every retry falls inside the limit")
        XCTAssertEqual(focusCalls(301, in: harness), 2 + rounds, "one raise per try, none after the last")
        XCTAssertFalse(harness.gridFocus.hasPendingFocus(forSpace: "30"), "the waiting focus is dropped at the limit")
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("state.focused:") })

        // A later visit to the space raises nothing.
        harness.windowController.raiseResults[301] = nil
        try await space30Activated(in: harness)
        XCTAssertEqual(focusCalls(301, in: harness), 2 + rounds)
    }

    // No gap between the switch and the waiting entry: the entry is there
    // while the raise is in flight, so a space that arrives that early still
    // commits the pick.
    func test_space_arriving_while_the_switch_is_issued_commits_the_pick() async {
        let harness = await makeHarness()
        harness.windowController.raiseResults[301] = .unconfirmed
        let armedDuringRaise = PickEventLog()
        harness.windowController.duringFocus = { [harness] windowID in
            guard windowID == 301, armedDuringRaise.events.isEmpty else { return }
            armedDuringRaise.add("armed:\(harness.gridFocus.hasPendingFocus(forSpace: "30"))")
            // The space is showing before the raise has returned.
            self.showSpace30(in: harness)
            harness.windowController.raiseResults[301] = nil
            try? await self.space30Activated(in: harness)
        }

        let result = await pick(301, warpMouse: true, in: harness)

        XCTAssertEqual(armedDuringRaise.events, ["armed:true"],
                       "the waiting entry must exist before the raise is issued")
        XCTAssertTrue(result.success, result.message)
        XCTAssertTrue(harness.log.events.contains("state.focused:301"), "events: \(harness.log.events)")
        XCTAssertTrue(harness.log.events.contains("warp:480,540"))
        let focusedOnSpace30 = await harness.gridState.getFocusedWindow(spaceID: "30")
        XCTAssertEqual(focusedOnSpace30, 301, "the pick is committed although the space came early")
        XCTAssertFalse(harness.gridFocus.hasPendingFocus(forSpace: "30"))
        XCTAssertEqual(harness.retries.count, 0)
    }

    // Nothing was issued for a window on a space that is not showing: the
    // entry armed before the raise is taken back, and so is the restore
    // target. A later visit to that space raises nothing and restores its own
    // window.
    func test_nothing_issued_takes_the_waiting_entry_and_the_restore_target_back() async throws {
        let harness = await makeHarness()
        harness.windowController.raiseResults[301] = .notIssued

        let result = await pick(301, warpMouse: true, in: harness)

        XCTAssertEqual(result.failure, .refused)
        XCTAssertEqual(harness.log.events.filter { !$0.hasPrefix("borders:") },
                       ["state.restore:30:301", "focus:301", "state.restore:30:300"])
        XCTAssertEqual(harness.stateProvider.state.spaces["30"]?.lastFocusedWindowID, 300)
        XCTAssertFalse(harness.gridFocus.hasPendingFocus(forSpace: "30"))

        harness.windowController.raiseResults[301] = nil
        showSpace30(in: harness)
        try await space30Activated(in: harness)
        XCTAssertEqual(focusCalls(301, in: harness), 1, "a pick that issued nothing must not be confirmed later")
    }

    // A newer focus command arrives after the confirm has started and before
    // it raises: the confirm raises nothing and commits nothing.
    func test_newer_focus_command_before_the_confirms_raise_wins() async throws {
        let harness = await makeHarness()
        harness.windowController.raiseResults[301] = .unconfirmed
        _ = await pick(301, warpMouse: true, in: harness)
        showSpace30(in: harness)
        harness.windowController.raiseResults[301] = nil

        // Let the picker session's detached border sync finish first: it reads
        // the state too, and must not be the reader the hook below catches.
        await waitFor("the end-of-session border sync", in: harness) { events in
            events.contains { $0.hasPrefix("borders:") }
        }

        // The confirm reads the state before it raises; the newer command runs
        // to its end at that point.
        let executor = harness.executor
        let gridFocus = harness.gridFocus
        let hook = PickEventLog()
        harness.stateProvider.onNextGetState = {
            // The confirm has taken the waiting entry: it is under way.
            hook.add("confirm under way:\(!gridFocus.hasPendingFocus(forSpace: "30"))")
            _ = await executor.submit("@focus window 102")
        }
        try await space30Activated(in: harness)

        XCTAssertEqual(hook.events, ["confirm under way:true"],
                       "the newer command must run while the confirm is under way")
        XCTAssertTrue(harness.log.events.contains("state.focused:102"))
        XCTAssertEqual(focusCalls(301, in: harness), 1, "a confirm that lost must not raise")
        XCTAssertFalse(harness.log.events.contains("state.focused:301"))
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("warp:") })
        XCTAssertEqual(harness.stateProvider.state.metadata.focusedWindowID, 102)
        let focusedOnSpace30 = await harness.gridState.getFocusedWindow(spaceID: "30")
        XCTAssertEqual(focusedOnSpace30, 300)
        XCTAssertFalse(harness.gridFocus.hasPendingFocus(forSpace: "30"))
        XCTAssertEqual(harness.retries.count, 0, "a confirm that lost is not retried")
    }

    // A newer focus command arrives while the confirm's raise is in flight:
    // the raise is out, but the confirm commits nothing over the newer focus.
    func test_newer_focus_command_during_the_confirms_raise_wins() async throws {
        let harness = await makeHarness()
        harness.windowController.raiseResults[301] = .unconfirmed
        _ = await pick(301, warpMouse: true, in: harness)
        showSpace30(in: harness)
        harness.windowController.raiseResults[301] = nil

        let executor = harness.executor
        let ran = PickEventLog()
        harness.windowController.duringFocus = { windowID in
            guard windowID == 301, ran.events.isEmpty else { return }
            ran.add("newer command")
            _ = await executor.submit("@focus window 102")
        }
        try await space30Activated(in: harness)

        XCTAssertEqual(ran.events, ["newer command"])
        XCTAssertEqual(focusCalls(301, in: harness), 2)
        XCTAssertFalse(harness.log.events.contains("state.focused:301"),
                       "the confirm must not commit over a newer focus: \(harness.log.events)")
        XCTAssertFalse(harness.log.events.contains { $0.hasPrefix("warp:") })
        XCTAssertEqual(harness.stateProvider.state.metadata.focusedWindowID, 102)
        let focusedOnSpace30 = await harness.gridState.getFocusedWindow(spaceID: "30")
        XCTAssertEqual(focusedOnSpace30, 300)
        let focusedOnSpace10 = await harness.gridState.getFocusedWindow(spaceID: "10")
        XCTAssertEqual(focusedOnSpace10, 102)
        XCTAssertFalse(harness.gridFocus.hasPendingFocus(forSpace: "30"))
        XCTAssertEqual(harness.retries.count, 0, "a confirm that lost is not retried")
    }

    // A newer focus command also wins over a confirm that waits for its retry.
    func test_newer_focus_command_cancels_a_waiting_retry() async throws {
        let harness = await makeHarness()
        harness.windowController.raiseResults[301] = .unconfirmed
        _ = await pick(301, warpMouse: true, in: harness)
        showSpace30(in: harness)
        try await space30Activated(in: harness)
        let retry = try XCTUnwrap(harness.retries.takeNext())

        let newer = await harness.executor.submit("@focus window 102")
        XCTAssertTrue(newer.success, newer.message)
        harness.windowController.raiseResults[301] = nil
        harness.clock.advance(by: retry.delay)
        await retry.retry()

        XCTAssertEqual(focusCalls(301, in: harness), 2, "the retry must not raise after a newer focus")
        XCTAssertFalse(harness.log.events.contains("state.focused:301"))
        XCTAssertEqual(harness.retries.count, 0)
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

// What PickerManager does with the window that was focused when the picker
// opened: which outcomes give focus back to it, and that it never outlives
// the picker it was saved for.
@MainActor
final class PickerManagerRestoreTests: XCTestCase {

    private final class RestoreLog: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        func add(_ event: String) { lock.withLock { recorded.append(event) } }
        var events: [String] { lock.withLock { recorded } }
    }

    private final class RestoreStateWriter: FocusStateWriter, @unchecked Sendable {
        private let log: RestoreLog
        init(log: RestoreLog) { self.log = log }
        func setFocusedWindow(_ windowID: UInt32) async { log.add("state.focused:\(windowID)") }
        func overrideActiveSpace(_ spaceID: UInt64) async { log.add("state.space:\(spaceID)") }
        func setSpaceRestoreTarget(spaceID: UInt64, windowID: UInt32?) async -> UInt32? {
            log.add("state.restore:\(spaceID):\(windowID ?? 0)")
            return nil
        }
    }

    private var scratchDir: URL!

    override func setUp() async throws {
        scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("picker-restore-tests-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratchDir)
    }

    // A picker with its restore observed instead of performed, and a history
    // kept in a scratch file.
    private func makeManager(log: RestoreLog) -> (PickerManager, RestoreStateWriter) {
        let history = PickerHistory(filePath: scratchDir.appendingPathComponent("history.json").path)
        let manager = PickerManager(history: history)
        let writer = RestoreStateWriter(log: log)
        manager._test_setRestorePorts(
            raiseWindow: { pid, windowID in
                log.add("raise:\(pid):\(windowID)")
                return true
            },
            focusStateWriter: writer
        )
        return (manager, writer)
    }

    private func waitFor(_ event: String, in log: RestoreLog) async {
        // The bound only ends a hang; no test depends on it elapsing.
        for _ in 0..<3000 {
            if log.events.contains(event) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(event); events: \(log.events)")
    }

    private let before = PickerPreviousWindow(windowID: 101, pid: 42)

    // The command path, refusing every command and recording what it was sent.
    private final class RefusingRunner: CommandRunning, @unchecked Sendable {
        private let log: RestoreLog
        init(log: RestoreLog) { self.log = log }
        func run(_ command: String) async -> CommandResult {
            log.add("cmd:\(command)")
            return .error("refused")
        }
    }

    // A window entry as the picker's window source builds it.
    private func windowItem(_ windowID: UInt32) -> PickerItem {
        PickerItem(
            id: "window:\(windowID)",
            title: "window \(windowID)",
            metadata: ["action": "focusWindow", "pid": "42", "windowID": "\(windowID)"]
        )
    }

    // The whole way from the picker's result: a pick that the command path
    // refuses restores the window focused when THIS picker opened -- nothing
    // when it opened with no focused window, whatever an earlier picker saved.
    func test_refused_pick_restores_only_what_was_focused_when_this_picker_opened() async {
        let log = RestoreLog()
        let (manager, _) = makeManager(log: log)
        let runner = RefusingRunner(log: log)
        manager.setCommandExecutor(CommandExecutor(runner: runner))

        // An earlier picker saved 101 and was closed without a result (the
        // toggle). This picker opens with no focused window; its pick is refused.
        manager.beginSession(warpMouse: false, previous: before)
        manager.beginSession(warpMouse: false, previous: nil)
        manager.handleResult(.selected(windowItem(103)))
        XCTAssertNil(manager._test_previousWindow, "a pick must clear the saved window")
        await manager._test_lastPickTask?.value
        XCTAssertEqual(log.events, ["cmd:@focus window 103"],
                       "a refused pick must not raise a window saved by an earlier picker")

        // The next picker opens with 202 focused: a refused pick restores 202.
        manager.beginSession(warpMouse: true, previous: PickerPreviousWindow(windowID: 202, pid: 77))
        manager.handleResult(.selected(windowItem(103)))
        await manager._test_lastPickTask?.value
        await waitFor("state.focused:202", in: log)
        XCTAssertEqual(Array(log.events.dropFirst()), [
            "cmd:@focus window 103 --mouse",
            "raise:77:202",
            "state.focused:202",
        ])

        // That restore used the saved window up: a later picker that opens
        // with no focused window and is refused restores nothing.
        manager.beginSession(warpMouse: false, previous: nil)
        manager.handleResult(.selected(windowItem(103)))
        await manager._test_lastPickTask?.value
        XCTAssertEqual(log.events.count, 5, "events: \(log.events)")
        XCTAssertEqual(log.events.last, "cmd:@focus window 103")
    }

    // Refused before anything was raised: focus goes back to the window that
    // had it when the picker opened, and StateManager is told.
    func test_real_refusal_restores_the_window_focused_before() async {
        let log = RestoreLog()
        let (manager, _) = makeManager(log: log)
        var sessionEnded = false

        let result = await manager.focusPicked(
            windowID: 103,
            warpMouse: false,
            previous: before,
            submit: { _ in .error("window 103 is minimized") },
            endSession: {
                // The restore happens while the picker's session is open.
                XCTAssertEqual(log.events.first, "raise:42:101")
                sessionEnded = true
            }
        )

        XCTAssertEqual(result.failure, .refused)
        XCTAssertTrue(sessionEnded)
        await waitFor("state.focused:101", in: log)
        XCTAssertEqual(log.events, ["raise:42:101", "state.focused:101"])
    }

    // The raise was issued but could not be confirmed: the pick stands.
    // Raising the old window again would undo what the user chose.
    func test_unconfirmed_raise_does_not_restore_the_window_focused_before() async {
        let log = RestoreLog()
        let (manager, _) = makeManager(log: log)
        var sessionEnded = false

        let result = await manager.focusPicked(
            windowID: 301,
            warpMouse: false,
            previous: before,
            submit: { _ in .unconfirmed("focus of window 301 was issued but could not be confirmed") },
            endSession: { sessionEnded = true }
        )

        XCTAssertEqual(result.failure, .unconfirmed)
        XCTAssertTrue(sessionEnded)
        // A restore raises before focusPicked returns, so its absence shows now.
        XCTAssertEqual(log.events, [], "nothing may be raised or recorded after an unconfirmed pick")
    }

    // The saved window belongs to one picker: every open replaces it (also
    // with "none", as when pick.show runs with no focused window), and every
    // result -- a pick or a cancel -- uses it up.
    func test_saved_window_is_replaced_on_every_open_and_cleared_by_every_result() async {
        let log = RestoreLog()
        let (manager, _) = makeManager(log: log)

        // A pick ends the first picker. Its saved window is gone afterwards.
        manager.beginSession(warpMouse: false, previous: before)
        XCTAssertEqual(manager._test_previousWindow, before)
        manager.handleResult(.selected(PickerItem(id: "test:no-action", title: "no action")))
        XCTAssertNil(manager._test_previousWindow, "a pick must clear the saved window")

        // A picker that was closed without a result (the toggle) leaves its
        // window saved. The next picker opens with no focused window and is
        // cancelled: the earlier picker's window must not be restored.
        manager.beginSession(warpMouse: false, previous: before)
        manager.beginSession(warpMouse: false, previous: nil)
        XCTAssertNil(manager._test_previousWindow, "an open with no focused window must clear the saved one")
        manager.handleResult(.cancelled)
        XCTAssertEqual(log.events, [], "a cancel must not restore a window saved by an earlier picker")

        // A stale window is replaced by the one focused when THIS picker opens.
        manager.beginSession(warpMouse: false, previous: before)
        manager.beginSession(warpMouse: false, previous: PickerPreviousWindow(windowID: 202, pid: 77))
        manager.handleResult(.cancelled)
        await waitFor("state.focused:202", in: log)
        XCTAssertEqual(log.events, ["raise:77:202", "state.focused:202"])
        XCTAssertNil(manager._test_previousWindow, "a cancel must clear the saved window")
    }

    // What each way of opening the picker hands to show(): the focused window
    // and its pid, or nothing when there is no usable one.
    func test_previous_window_is_read_from_the_focused_window() {
        var state = WindowManagerState()
        XCTAssertNil(PickerPreviousWindow.focused(in: state))

        var window = WindowState(id: 101)
        window.pid = 42
        state.windows["101"] = window
        state.metadata.focusedWindowID = 101
        XCTAssertEqual(PickerPreviousWindow.focused(in: state), before)

        state.metadata.focusedWindowID = 999
        XCTAssertNil(PickerPreviousWindow.focused(in: state), "a focused window the state does not know has no pid to raise")

        // A window with no process cannot be raised: nothing to go back to.
        state.windows["999"] = WindowState(id: 999)
        state.windows["999"]?.pid = 0
        XCTAssertNil(PickerPreviousWindow.focused(in: state))

        // Window ID 0 means "no window", even if the state has such an entry.
        var zero = WindowState(id: 0)
        zero.pid = 42
        state.windows["0"] = zero
        state.metadata.focusedWindowID = 0
        XCTAssertNil(PickerPreviousWindow.focused(in: state))
    }
}

// The real StateManager behind the FocusStateWriter port: the restore target
// is the window restoreFocusForSpace raises when the space is next shown.
final class SpaceRestoreTargetTests: XCTestCase {

    func test_restore_target_replaces_the_space_last_focused_window() async {
        let previous = await StateManager.shared.getState()
        var state = WindowManagerState()
        var space = SpaceState(id: 30, uuid: "SPACE-30", type: "user", displayUUID: "DISP-LEFT")
        space.lastFocusedWindowID = 300
        state.spaces["30"] = space
        await StateManager.shared._test_setState(state)

        let replaced = await StateManager.shared.setSpaceRestoreTarget(spaceID: 30, windowID: 301)
        let afterSet = await StateManager.shared.getState().spaces["30"]?.lastFocusedWindowID
        let replacedAgain = await StateManager.shared.setSpaceRestoreTarget(spaceID: 30, windowID: replaced)
        let afterPutBack = await StateManager.shared.getState().spaces["30"]?.lastFocusedWindowID
        let unknownSpace = await StateManager.shared.setSpaceRestoreTarget(spaceID: 99, windowID: 301)

        // Restore before asserting (never an un-awaited Task in defer).
        await StateManager.shared._test_setState(previous)

        XCTAssertEqual(replaced, 300)
        XCTAssertEqual(afterSet, 301)
        XCTAssertEqual(replacedAgain, 301)
        XCTAssertEqual(afterPutBack, 300)
        XCTAssertNil(unknownSpace)
    }
}
