import CoreGraphics
import Foundation
import XCTest
@testable import GridServer

final class GridGeometrySnapshotTests: XCTestCase {

    // MARK: - 1. Snapshot Geometry Math vs GridApply

    func testSnapshotCellBoundsMatchGridApplyWithRatiosPaddingAndOffset() throws {
        // 2x2 grid with asymmetric track ratios, layout padding, per-cell padding override,
        // and display offset — exercises the exact calculation path used by GridApply.
        let cellPadding = GridPadding(
            top: GridPaddingValue(pixels: 12),
            right: GridPaddingValue(pixels: 16),
            bottom: GridPaddingValue(pixels: 20),
            left: GridPaddingValue(pixels: 24)
        )
        let layoutPadding = GridPadding(
            top: GridPaddingValue(baseMultiple: 1.0, isRelative: true),
            right: GridPaddingValue(baseMultiple: 1.0, isRelative: true),
            bottom: GridPaddingValue(baseMultiple: 1.0, isRelative: true),
            left: GridPaddingValue(baseMultiple: 1.0, isRelative: true)
        )

        let layout = GridLayoutDef(
            id: "studio-split",
            name: "Studio Split",
            description: "2x2 test layout",
            columns: [GridTrackSize(type: .fr, value: 1), GridTrackSize(type: .fr, value: 1)],
            rows: [GridTrackSize(type: .fr, value: 1), GridTrackSize(type: .fr, value: 1)],
            cells: [
                GridCellDef(id: "left", columnStart: 1, columnEnd: 2, rowStart: 1, rowEnd: 3, stackMode: .tabs, padding: cellPadding, windowSpacing: nil, border: nil),
                GridCellDef(id: "topRight", columnStart: 2, columnEnd: 3, rowStart: 1, rowEnd: 2, stackMode: .tabs, padding: nil, windowSpacing: nil, border: nil),
                GridCellDef(id: "bottomRight", columnStart: 2, columnEnd: 3, rowStart: 2, rowEnd: 3, stackMode: .tabs, padding: nil, windowSpacing: nil, border: nil),
            ],
            cellModes: [:],
            padding: layoutPadding,
            windowSpacing: nil
        )

        let visibleFrame = CGRect(x: 100, y: 25, width: 1000, height: 800)
        let fullFrame = CGRect(x: 100, y: 0, width: 1000, height: 825)
        let columnRatios = [0.6, 0.4]
        let rowRatios = [0.25, 0.75]
        let baseSpacing = 8.0
        let displayOffset = GridDisplayOffset(x: 4, y: -2)

        // Compute reference placements via GridApply's exact path (1 window per cell in tabs mode).
        let calculated = GridLayout.calculateLayoutWithRatios(
            layout: layout,
            screenRect: visibleFrame,
            gap: 0,
            columnRatios: columnRatios,
            rowRatios: rowRatios
        )
        let assignments: [String: [UInt32]] = [
            "left": [101],
            "topRight": [201],
            "bottomRight": [301],
        ]
        let appliedPlacements = GridLayout.calculateAllWindowPlacements(
            calculatedLayout: calculated,
            layout: layout,
            assignments: assignments,
            cellModes: [:],
            cellRatios: [:],
            defaultMode: .tabs,
            baseSpacing: baseSpacing,
            settingsPadding: nil,
            settingsWindowSpacing: nil
        ).map { p in
            GridWindowPlacement(
                windowID: p.windowID,
                bounds: p.bounds.offsetBy(dx: displayOffset.x, dy: displayOffset.y)
            )
        }
        let appliedByWindowID = Dictionary(uniqueKeysWithValues: appliedPlacements.map { ($0.windowID, $0.bounds) })

        // Build snapshot via GridGeometrySnapshotBuilder.
        var wmState = WindowManagerState()
        wmState.displays = [
            DisplayState(
                uuid: "DISP-MAIN",
                currentSpaceID: 42,
                spaces: [42],
                displayID: 7,
                name: "Studio Display",
                frame: fullFrame,
                visibleFrame: visibleFrame,
                backingScaleFactor: 2.0,
                isMain: true
            )
        ]

        var spaceState = GridSpaceStateData()
        spaceState.spaceId = "42"
        spaceState.currentLayoutId = "studio-split"
        spaceState.columnRatios = columnRatios
        spaceState.rowRatios = rowRatios
        spaceState.focusedCell = "left"
        spaceState.cells = [
            "left": {
                var c = GridCellStateData(cellId: "left")
                c.windows = [101, 102]
                c.lastFocusedWid = 102
                return c
            }(),
            "topRight": {
                var c = GridCellStateData(cellId: "topRight")
                c.windows = [201]
                c.lastFocusedIdx = 0
                return c
            }(),
            "bottomRight": {
                var c = GridCellStateData(cellId: "bottomRight")
                c.windows = [301]
                c.lastFocusedWid = 301
                return c
            }(),
        ]

        let snapshot = GridGeometrySnapshotBuilder.build(
            revision: 5,
            wmState: wmState,
            spaces: ["42": spaceState],
            layouts: ["studio-split": layout],
            baseSpacing: baseSpacing,
            settingsPadding: nil,
            displayOffsets: ["DISP-MAIN": displayOffset],
            borderWindowIDs: [9001, 9002]
        )

        XCTAssertEqual(snapshot.revision, 5)
        XCTAssertEqual(snapshot.borderWindowIDs, [9001, 9002])
        XCTAssertEqual(snapshot.displays.count, 1)

        let display = try XCTUnwrap(snapshot.displays.first)
        XCTAssertEqual(display.uuid, "DISP-MAIN")
        XCTAssertEqual(display.displayID, 7)
        XCTAssertEqual(display.globalBounds, GridGeometryRect(fullFrame))
        XCTAssertEqual(display.visibleBounds, GridGeometryRect(visibleFrame))
        XCTAssertEqual(display.scale, 2.0)
        XCTAssertEqual(display.activeSpaceID, "42")
        XCTAssertEqual(display.layoutID, "studio-split")
        XCTAssertEqual(display.cells.count, 3)

        // Every cell's snapshot bounds must match GridApply's placement bounds exactly.
        let leftCell = try XCTUnwrap(display.cells.first { $0.id == "left" })
        XCTAssertEqual(leftCell.bounds, GridGeometryRect(try XCTUnwrap(appliedByWindowID[101])))
        XCTAssertEqual(leftCell.focusedWindowID, 102)
        XCTAssertEqual(leftCell.windowIDs, [101, 102])

        let topRightCell = try XCTUnwrap(display.cells.first { $0.id == "topRight" })
        XCTAssertEqual(topRightCell.bounds, GridGeometryRect(try XCTUnwrap(appliedByWindowID[201])))
        XCTAssertEqual(topRightCell.focusedWindowID, 201)

        let bottomRightCell = try XCTUnwrap(display.cells.first { $0.id == "bottomRight" })
        XCTAssertEqual(bottomRightCell.bounds, GridGeometryRect(try XCTUnwrap(appliedByWindowID[301])))
        XCTAssertEqual(bottomRightCell.focusedWindowID, 301)

        // Verify exact numeric values for "left":
        // raw col0 = [100, 100+600], raw rows = [25, 25+800]
        // cellPadding(l=24, t=12, r=16, b=20) -> x=124, y=37, w=560, h=768
        // displayOffset(x=+4, y=-2) -> x=128, y=35, w=560, h=768
        XCTAssertEqual(leftCell.bounds, GridGeometryRect(x: 128, y: 35, width: 560, height: 768))
    }

    // MARK: - 2. JSON Contract Schema

    func testSnapshotJSONEncodingMatchesContractSchema() throws {
        let layout = GridLayoutDef(
            id: "single",
            name: "Single",
            description: "One cell",
            columns: [GridTrackSize(type: .fr, value: 1)],
            rows: [GridTrackSize(type: .fr, value: 1)],
            cells: [
                GridCellDef(id: "main", columnStart: 1, columnEnd: 2, rowStart: 1, rowEnd: 2, stackMode: .tabs, padding: nil, windowSpacing: nil, border: nil),
            ],
            cellModes: [:],
            padding: nil,
            windowSpacing: nil
        )

        var wmState = WindowManagerState()
        wmState.displays = [
            DisplayState(
                uuid: "DISP-1",
                currentSpaceID: 10,
                spaces: [10],
                displayID: 1,
                name: "Primary",
                frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1055),
                backingScaleFactor: 2.0,
                isMain: true
            ),
            // Second display with no applied layout
            DisplayState(
                uuid: "DISP-2",
                currentSpaceID: 20,
                spaces: [20],
                displayID: 2,
                name: "Secondary",
                frame: CGRect(x: 1920, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: 1920, y: 25, width: 1440, height: 875),
                backingScaleFactor: 1.0,
                isMain: false
            ),
        ]

        // Focus is on the secondary display, not the main one
        wmState.metadata.activeDisplayUUID = "DISP-2"

        var space10 = GridSpaceStateData()
        space10.spaceId = "10"
        space10.currentLayoutId = "single"
        // Empty cell (no windows) -> focusedWindowID should serialize as null
        space10.cells = ["main": GridCellStateData(cellId: "main")]

        let snapshot = GridGeometrySnapshotBuilder.build(
            revision: 3,
            wmState: wmState,
            spaces: ["10": space10],
            layouts: ["single": layout],
            baseSpacing: 0,
            settingsPadding: nil,
            displayOffsets: [:],
            borderWindowIDs: [555]
        )

        // Encode through Response + AnyCodable to test the exact wire format.
        let response = Response(id: "req-1", result: AnyCodable(snapshot))
        let data = try JSONEncoder().encode(response)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(root["result"] as? [String: Any])

        XCTAssertEqual(result["revision"] as? Int, 3)
        XCTAssertEqual(result["borderWindowIDs"] as? [Int], [555])
        XCTAssertEqual(result["activeDisplayUUID"] as? String, "DISP-2")

        let displays = try XCTUnwrap(result["displays"] as? [[String: Any]])
        XCTAssertEqual(displays.count, 2)

        let first = displays[0]
        XCTAssertEqual(first["uuid"] as? String, "DISP-1")
        XCTAssertEqual(first["displayID"] as? Int, 1)
        XCTAssertEqual(first["scale"] as? Double, 2.0)
        XCTAssertEqual(first["activeSpaceID"] as? String, "10")
        XCTAssertEqual(first["layoutID"] as? String, "single")
        XCTAssertNotNil(first["globalBounds"] as? [String: Any])
        XCTAssertNotNil(first["visibleBounds"] as? [String: Any])

        let cells = try XCTUnwrap(first["cells"] as? [[String: Any]])
        XCTAssertEqual(cells.count, 1)
        XCTAssertEqual(cells[0]["id"] as? String, "main")
        XCTAssertTrue(cells[0]["focusedWindowID"] is NSNull)
        XCTAssertEqual(cells[0]["windowIDs"] as? [Int], [])
        let cellBounds = try XCTUnwrap(cells[0]["bounds"] as? [String: Any])
        XCTAssertEqual(cellBounds["x"] as? Double, 0)
        XCTAssertEqual(cellBounds["y"] as? Double, 25)
        XCTAssertEqual(cellBounds["width"] as? Double, 1920)
        XCTAssertEqual(cellBounds["height"] as? Double, 1055)

        // Unlaid-out display reports empty layoutID and empty cells
        let second = displays[1]
        XCTAssertEqual(second["layoutID"] as? String, "")
        XCTAssertEqual((second["cells"] as? [[String: Any]])?.count, 0)
    }

    // MARK: - 3. Revision Counter Monotonicity & Event Emission

    func testGeometryRevisionCounterMonotonicityAndEventEmission() async {
        let notifier = GridGeometryNotifier()
        XCTAssertEqual(notifier.currentRevision, 0)

        let lock = NSLock()
        var emitted: [(revision: Int, reason: String, spaceID: String?)] = []
        notifier.onEventEmitted = { rev, reason, spaceID in
            lock.lock()
            emitted.append((rev, reason, spaceID))
            lock.unlock()
        }

        // Sequential notifications strictly increase
        let r1 = notifier.notifyGeometryChanged(reason: "layout.apply", spaceID: "10")
        let r2 = notifier.notifyGeometryChanged(reason: "cell.layout", spaceID: "10")
        let r3 = notifier.notifyGeometryChanged(reason: "window.move", spaceID: "20")
        XCTAssertEqual([r1, r2, r3], [1, 2, 3])
        XCTAssertEqual(notifier.currentRevision, 3)

        // Concurrent notifications produce unique, contiguous, strictly increasing revisions
        let concurrentCount = 25
        let concurrentRevs = await withTaskGroup(of: Int.self, returning: [Int].self) { group in
            for i in 0..<concurrentCount {
                group.addTask {
                    notifier.notifyGeometryChanged(reason: "concurrent.\(i)", spaceID: "10")
                }
            }
            var collected: [Int] = []
            for await rev in group {
                collected.append(rev)
            }
            return collected
        }

        XCTAssertEqual(concurrentRevs.sorted(), Array(4...(3 + concurrentCount)))
        XCTAssertEqual(notifier.currentRevision, 3 + concurrentCount)

        let (totalEmitted, emittedRevisions, firstThree): (Int, [Int], [(revision: Int, reason: String, spaceID: String?)]) = lock.withLock {
            (emitted.count, emitted.map(\.revision), Array(emitted.prefix(3)))
        }

        XCTAssertEqual(totalEmitted, 3 + concurrentCount)
        // Serialized increment + broadcast guarantees emitted revisions are strictly in order
        XCTAssertEqual(emittedRevisions, Array(1...(3 + concurrentCount)))
        XCTAssertEqual(firstThree[0].revision, 1)
        XCTAssertEqual(firstThree[0].reason, "layout.apply")
        XCTAssertEqual(firstThree[0].spaceID, "10")
        XCTAssertEqual(firstThree[1].revision, 2)
        XCTAssertEqual(firstThree[1].reason, "cell.layout")
        XCTAssertEqual(firstThree[2].revision, 3)
        XCTAssertEqual(firstThree[2].reason, "window.move")
        XCTAssertEqual(firstThree[2].spaceID, "20")
    }

    // MARK: - 4. Border Window ID Collection

    func testBorderWindowIDCollectionExcludesZerosDeduplicatesAndSorts() async {
        // Pure helper checks
        XCTAssertEqual(
            SimpleBorderManager.collectBorderWindowIDs(activeWindowID: nil, inactiveWindowIDs: []),
            []
        )
        XCTAssertEqual(
            SimpleBorderManager.collectBorderWindowIDs(activeWindowID: 0, inactiveWindowIDs: [0, 300, 100, 300]),
            [100, 300]
        )
        XCTAssertEqual(
            SimpleBorderManager.collectBorderWindowIDs(activeWindowID: 250, inactiveWindowIDs: [400, 100, 250]),
            [100, 250, 400]
        )

        // Live SimpleBorderManager query with synthetic BorderWindow instances
        let manager = SimpleBorderManager(connectionID: 0)
        let initialIDs = await manager.activeBorderWindowIDs()
        XCTAssertEqual(initialIDs, [])

        await manager._test_setSyntheticBorders(
            active: (windowID: 8002, targetWindowID: 101),
            inactive: [
                (windowID: 8005, targetWindowID: 102),
                (windowID: 8001, targetWindowID: 103),
                (windowID: 0, targetWindowID: 104),
            ]
        )

        let collected = await manager.activeBorderWindowIDs()
        XCTAssertEqual(collected, [8001, 8002, 8005])
    }

    // MARK: - 5. MessageHandler RPC Round-Trip

    func testGridGeometrySnapshotRPCHandlerReturnsLiveRevisionAndBorders() async throws {
        let handler = MessageHandler()
        let borderManager = SimpleBorderManager(connectionID: 0)
        await borderManager._test_setSyntheticBorders(
            active: (windowID: 7701, targetWindowID: 500),
            inactive: []
        )
        handler.simpleBorderManager = borderManager

        let notifier = GridGeometryNotifier()
        notifier.notifyGeometryChanged(reason: "layout.apply", spaceID: "1")
        notifier.notifyGeometryChanged(reason: "cell.layout", spaceID: "1")

        let gridState = GridState(storage: InMemoryGridStorage())
        let gridConfig = GridConfig()
        let gridFocus = GridFocus()
        let gridCellOps = GridCellOps()
        let gridWindowMove = GridWindowMove()
        let gridApply = GridApply()
        let gridResize = GridResize()
        let gridNudge = GridNudge()
        let windowManipulator = WindowManipulator(connectionID: 0)
        let gridReconciler = GridReconciler()
        let gridRecorder = GridRecorder(gridState: gridState, gridConfig: gridConfig, stateManager: StateManager.shared)
        let gridTerminalManager = GridTerminalManager(
            windowManipulator: windowManipulator,
            stateManager: StateManager.shared,
            gridReconciler: gridReconciler
        )
        let router = GridCommandRouter(
            gridFocus: gridFocus,
            gridCellOps: gridCellOps,
            gridWindowMove: gridWindowMove,
            gridApply: gridApply,
            gridResize: gridResize,
            gridNudge: gridNudge,
            gridState: gridState,
            gridConfig: gridConfig,
            stateManager: StateManager.shared,
            windowManipulator: windowManipulator,
            gridReconciler: gridReconciler,
            simpleBorderManager: borderManager,
            gridRecorder: gridRecorder,
            gridTerminalManager: gridTerminalManager,
            geometryNotifier: notifier
        )
        let executor = CommandExecutor(runner: router)

        handler.registerGridHandlers(
            router: router,
            executor: executor,
            gridState: gridState,
            gridConfig: gridConfig,
            stateManager: StateManager.shared,
            geometryNotifier: notifier
        )
        handler.finalizeRegistration()

        let request = Request(id: "geom-1", method: "grid.geometry.snapshot")
        let response: Response = await withCheckedContinuation { continuation in
            handler.handle(request: request) { resp in
                continuation.resume(returning: resp)
            }
        }

        XCTAssertNil(response.error)
        XCTAssertEqual(response.id, "geom-1")

        let data = try JSONEncoder().encode(response)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(root["result"] as? [String: Any])
        XCTAssertEqual(result["revision"] as? Int, 2)
        XCTAssertEqual(result["borderWindowIDs"] as? [Int], [7701])
        XCTAssertNotNil(result["displays"] as? [[String: Any]])
    }

    // MARK: - 6. Snapshot Revision-Consistency Retry

    func testSnapshotCaptureRetriesWhenRevisionChangesMidCapture() async {
        let notifier = GridGeometryNotifier()
        notifier.notifyGeometryChanged(reason: "init", spaceID: "1")

        // Case 1: revision changes during attempt 0, stable during attempt 1 -> 2 attempts, returns rev 2
        var attempts = 0
        let consistent = await GridGeometrySnapshotBuilder.captureWithRevisionCheck(
            notifier: notifier,
            maxRetries: 2
        ) { rev in
            attempts += 1
            if attempts == 1 {
                notifier.notifyGeometryChanged(reason: "concurrent.apply", spaceID: "1")
            }
            return GridGeometrySnapshot(revision: rev, displays: [], borderWindowIDs: [])
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(consistent.revision, 2)

        // Case 2: revision changes on every attempt -> caps at 1 initial + 2 retries = 3 attempts
        var boundedAttempts = 0
        let bounded = await GridGeometrySnapshotBuilder.captureWithRevisionCheck(
            notifier: notifier,
            maxRetries: 2
        ) { rev in
            boundedAttempts += 1
            notifier.notifyGeometryChanged(reason: "churn.\(boundedAttempts)", spaceID: "1")
            return GridGeometrySnapshot(revision: rev, displays: [], borderWindowIDs: [])
        }
        XCTAssertEqual(boundedAttempts, 3)
        XCTAssertEqual(bounded.revision, 4)
    }

    // MARK: - 7. GridReconciler Geometry Change Notifications

    func testGridReconcilerEmitsGeometryChangedForSpaceDisplayAndConfigEvents() async {
        let notifier = GridGeometryNotifier()
        let lock = NSLock()
        var reasons: [(revision: Int, reason: String, spaceID: String?)] = []
        notifier.onEventEmitted = { rev, reason, spaceID in
            lock.lock()
            reasons.append((rev, reason, spaceID))
            lock.unlock()
        }

        let reconciler = GridReconciler()
        reconciler.setGeometryNotifier(notifier)

        reconciler.handleConfigReload()
        await reconciler._test_handle(.spaceActivated(spaceID: "42", displayUUID: "DISP-1"))
        await reconciler._test_handle(.displayDisconnected(displayUUID: "DISP-1"))

        let recorded = lock.withLock { reasons }
        XCTAssertEqual(recorded.map(\.reason), ["config.reload", "space.activated", "display.disconnected"])
        XCTAssertEqual(recorded.map(\.revision), [1, 2, 3])
        XCTAssertEqual(recorded[1].spaceID, "42")
    }
}
