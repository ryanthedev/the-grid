import XCTest
import CoreGraphics
@testable import GridServer

final class GridFocusMultiMonitorTests: XCTestCase {

    // MARK: - Helpers

    private func makeDisplay(
        uuid: String,
        spaceID: UInt64,
        frame: CGRect,
        isMain: Bool = false
    ) -> DisplayState {
        DisplayState(
            uuid: uuid,
            currentSpaceID: spaceID,
            spaces: [spaceID],
            displayID: isMain ? 1 : 2,
            name: uuid,
            frame: frame,
            visibleFrame: frame,
            backingScaleFactor: 2.0,
            isMain: isMain
        )
    }

    private func makeWindow(id: UInt32, pid: pid_t = 42, spaceID: UInt64) -> WindowState {
        var w = WindowState(id: id)
        w.pid = pid
        w.spaces = [spaceID]
        w.role = "AXWindow"
        w.subrole = "AXStandardWindow"
        return w
    }

    private func threeColLayout() -> GridLayoutYAML {
        GridLayoutYAML(
            id: "three-col",
            name: "Three Column",
            grid: GridGridYAML(columns: ["1fr", "1fr", "1fr"], rows: ["1fr"]),
            cells: [
                GridCellYAML(id: "left", column: "1/2", row: "1/2"),
                GridCellYAML(id: "mid", column: "2/3", row: "1/2"),
                GridCellYAML(id: "right", column: "3/4", row: "1/2"),
            ],
            cellModes: ["left": "tabs", "mid": "tabs", "right": "tabs"]
        )
    }

    private func staggeredThreeColLayout() -> GridLayoutYAML {
        GridLayoutYAML(
            id: "staggered-3col",
            name: "Staggered Three Column",
            grid: GridGridYAML(columns: ["1fr", "1fr", "1fr"], rows: ["1fr", "1fr"]),
            cells: [
                GridCellYAML(id: "left-bottom", column: "1/2", row: "2/3"),
                GridCellYAML(id: "mid", column: "2/3", row: "1/3"),
                GridCellYAML(id: "right-top", column: "3/4", row: "1/2"),
            ],
            cellModes: ["left-bottom": "tabs", "mid": "tabs", "right-top": "tabs"]
        )
    }

    // MARK: - (a) 2-column empty left cell -> @focus left falls through to cross-display

    func testTwoColumnEmptyLeftCellFallsThroughToCrossDisplay() async throws {
        let leftDisplay = makeDisplay(
            uuid: "DISP-LEFT",
            spaceID: 10,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true
        )
        let rightDisplay = makeDisplay(
            uuid: "DISP-RIGHT",
            spaceID: 20,
            frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        )

        var wmState = WindowManagerState()
        wmState.displays = [leftDisplay, rightDisplay]
        wmState.metadata.activeSpaceID = 20
        wmState.metadata.activeDisplayUUID = "DISP-RIGHT"
        wmState.metadata.focusedWindowID = 201
        wmState.windows["101"] = makeWindow(id: 101, spaceID: 10)
        wmState.windows["201"] = makeWindow(id: 201, spaceID: 20)

        let gridState = GridState(storage: InMemoryGridStorage())
        await gridState.setCurrentLayout(spaceID: "10", layoutID: "two-column-tabs", layoutIndex: 0)
        await gridState.setWindowAssignments(spaceID: "10", assignments: ["left": [], "right": [101]])
        await gridState.setFocus(spaceID: "10", cellID: "right", windowIndex: 0)

        await gridState.setCurrentLayout(spaceID: "20", layoutID: "two-column-tabs", layoutIndex: 0)
        await gridState.setWindowAssignments(spaceID: "20", assignments: ["left": [], "right": [201]])
        await gridState.setFocus(spaceID: "20", cellID: "right", windowIndex: 0)

        let gridConfig = GridConfig()
        let mockState = MockStateProvider(state: wmState)
        let mockWC = MockWindowController()
        mockWC.focusResult = true

        let gridFocus = GridFocus()
        gridFocus.setup(
            gridState: gridState,
            gridConfig: gridConfig,
            stateProvider: mockState,
            windowController: mockWC
        )

        let focusedWID = try await gridFocus.moveFocus(direction: .left, opts: MoveFocusOpts())
        XCTAssertEqual(focusedWID, 101, "Empty left cell must fall through to cross-display window 101")

        let targetFocusedCell = await gridState.getFocusedCell(spaceID: "10")
        XCTAssertEqual(targetFocusedCell, "right")
    }

    // MARK: - (b) 3-column empty middle cell -> @focus left skips to left cell

    func testThreeColumnEmptyMiddleCellSkipsToLeftCell() async throws {
        let display = makeDisplay(
            uuid: "DISP-1",
            spaceID: 10,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true
        )

        var wmState = WindowManagerState()
        wmState.displays = [display]
        wmState.metadata.activeSpaceID = 10
        wmState.metadata.activeDisplayUUID = "DISP-1"
        wmState.metadata.focusedWindowID = 302
        wmState.windows["301"] = makeWindow(id: 301, spaceID: 10)
        wmState.windows["302"] = makeWindow(id: 302, spaceID: 10)

        let gridState = GridState(storage: InMemoryGridStorage())
        await gridState.setCurrentLayout(spaceID: "10", layoutID: "three-col", layoutIndex: 0)
        await gridState.setWindowAssignments(
            spaceID: "10",
            assignments: ["left": [301], "mid": [], "right": [302]]
        )
        await gridState.setFocus(spaceID: "10", cellID: "right", windowIndex: 0)

        let gridConfig = GridConfig()
        await MainActor.run {
            gridConfig._test_setLayouts([threeColLayout()])
        }
        let mockState = MockStateProvider(state: wmState)
        let mockWC = MockWindowController()
        mockWC.focusResult = true

        let gridFocus = GridFocus()
        gridFocus.setup(
            gridState: gridState,
            gridConfig: gridConfig,
            stateProvider: mockState,
            windowController: mockWC
        )

        let focusedWID = try await gridFocus.moveFocus(direction: .left, opts: MoveFocusOpts())
        XCTAssertEqual(focusedWID, 301, "Empty middle cell must be skipped to reach left cell")

        let newFocusedCell = await gridState.getFocusedCell(spaceID: "10")
        XCTAssertEqual(newFocusedCell, "left")
    }

    func testStaggeredEmptyMiddleCellMultiHopWalksToFarNonEmptyCell() async throws {
        let display = makeDisplay(
            uuid: "DISP-1",
            spaceID: 10,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true
        )

        var wmState = WindowManagerState()
        wmState.displays = [display]
        wmState.metadata.activeSpaceID = 10
        wmState.metadata.activeDisplayUUID = "DISP-1"
        wmState.metadata.focusedWindowID = 402
        wmState.windows["401"] = makeWindow(id: 401, spaceID: 10)
        wmState.windows["402"] = makeWindow(id: 402, spaceID: 10)

        let gridState = GridState(storage: InMemoryGridStorage())
        await gridState.setCurrentLayout(spaceID: "10", layoutID: "staggered-3col", layoutIndex: 0)
        await gridState.setWindowAssignments(
            spaceID: "10",
            assignments: ["left-bottom": [401], "mid": [], "right-top": [402]]
        )
        await gridState.setFocus(spaceID: "10", cellID: "right-top", windowIndex: 0)

        let gridConfig = GridConfig()
        await MainActor.run {
            gridConfig._test_setLayouts([staggeredThreeColLayout()])
        }
        let mockState = MockStateProvider(state: wmState)
        let mockWC = MockWindowController()
        mockWC.focusResult = true

        let gridFocus = GridFocus()
        gridFocus.setup(
            gridState: gridState,
            gridConfig: gridConfig,
            stateProvider: mockState,
            windowController: mockWC
        )

        // right-top does not vertically overlap left-bottom directly; stepping
        // through empty mid via getAdjacentCells must reach left-bottom
        let focusedWID = try await gridFocus.moveFocus(direction: .left, opts: MoveFocusOpts())
        XCTAssertEqual(focusedWID, 401, "Multi-hop walk through empty mid cell must reach left-bottom")

        let newFocusedCell = await gridState.getFocusedCell(spaceID: "10")
        XCTAssertEqual(newFocusedCell, "left-bottom")
    }

    // MARK: - (c) Cross-display target with empty focusedCell falls back to non-empty cell

    func testCrossDisplayEmptyFocusedCellFallsBackToNonEmptyCell() async throws {
        let leftDisplay = makeDisplay(
            uuid: "DISP-LEFT",
            spaceID: 10,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true
        )
        let rightDisplay = makeDisplay(
            uuid: "DISP-RIGHT",
            spaceID: 20,
            frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        )

        var wmState = WindowManagerState()
        wmState.displays = [leftDisplay, rightDisplay]
        wmState.metadata.activeSpaceID = 20
        wmState.metadata.activeDisplayUUID = "DISP-RIGHT"
        wmState.metadata.focusedWindowID = 502
        wmState.windows["501"] = makeWindow(id: 501, spaceID: 10)
        wmState.windows["502"] = makeWindow(id: 502, spaceID: 20)

        let gridState = GridState(storage: InMemoryGridStorage())
        // Left display's focusedCell ("right") is completely empty while "left" has window 501
        await gridState.setCurrentLayout(spaceID: "10", layoutID: "two-column-tabs", layoutIndex: 0)
        await gridState.setWindowAssignments(spaceID: "10", assignments: ["left": [501], "right": []])
        await gridState.setFocus(spaceID: "10", cellID: "right", windowIndex: 0)

        await gridState.setCurrentLayout(spaceID: "20", layoutID: "two-column-tabs", layoutIndex: 0)
        await gridState.setWindowAssignments(spaceID: "20", assignments: ["left": [], "right": [502]])
        await gridState.setFocus(spaceID: "20", cellID: "right", windowIndex: 0)

        let gridConfig = GridConfig()
        let mockState = MockStateProvider(state: wmState)
        let mockWC = MockWindowController()
        mockWC.focusResult = true

        let gridFocus = GridFocus()
        gridFocus.setup(
            gridState: gridState,
            gridConfig: gridConfig,
            stateProvider: mockState,
            windowController: mockWC
        )

        let focusedWID = try await gridFocus.moveFocus(direction: .left, opts: MoveFocusOpts())
        XCTAssertEqual(focusedWID, 501, "Cross-display must fall back to non-empty cell when focusedCell is empty")

        let targetFocusedCell = await gridState.getFocusedCell(spaceID: "10")
        XCTAssertEqual(targetFocusedCell, "left")

        // Also verify fallback when focusedCell holds only a stale/dead window ID (not in wmState)
        await gridState.setWindowAssignments(spaceID: "10", assignments: ["left": [501], "right": [999]])
        await gridState.setFocus(spaceID: "10", cellID: "right", windowIndex: 0)
        let focusedWIDAfterStale = try await gridFocus.moveFocus(direction: .left, opts: MoveFocusOpts())
        XCTAssertEqual(focusedWIDAfterStale, 501, "Cross-display must skip focusedCell containing only dead windows")
    }

    func testWrapAroundSkipsEmptyOppositeEdgeCell() async throws {
        let display = makeDisplay(
            uuid: "DISP-1",
            spaceID: 10,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true
        )

        var wmState = WindowManagerState()
        wmState.displays = [display]
        wmState.metadata.activeSpaceID = 10
        wmState.metadata.activeDisplayUUID = "DISP-1"
        wmState.metadata.focusedWindowID = 602
        wmState.windows["601"] = makeWindow(id: 601, spaceID: 10)
        wmState.windows["602"] = makeWindow(id: 602, spaceID: 10)

        let gridState = GridState(storage: InMemoryGridStorage())
        await gridState.setCurrentLayout(spaceID: "10", layoutID: "three-col", layoutIndex: 0)
        // Moving right from right wraps to opposite edge (left), which is empty,
        // and must continue stepping right to mid
        await gridState.setWindowAssignments(
            spaceID: "10",
            assignments: ["left": [], "mid": [601], "right": [602]]
        )
        await gridState.setFocus(spaceID: "10", cellID: "right", windowIndex: 0)

        let gridConfig = GridConfig()
        await MainActor.run {
            gridConfig._test_setLayouts([threeColLayout()])
        }
        let mockState = MockStateProvider(state: wmState)
        let mockWC = MockWindowController()
        mockWC.focusResult = true

        let gridFocus = GridFocus()
        gridFocus.setup(
            gridState: gridState,
            gridConfig: gridConfig,
            stateProvider: mockState,
            windowController: mockWC
        )

        let focusedWID = try await gridFocus.moveFocus(direction: .right, opts: MoveFocusOpts())
        XCTAssertEqual(focusedWID, 601, "Wrap-around must skip empty opposite-edge cell to find mid")

        let newFocusedCell = await gridState.getFocusedCell(spaceID: "10")
        XCTAssertEqual(newFocusedCell, "mid")
    }
}
