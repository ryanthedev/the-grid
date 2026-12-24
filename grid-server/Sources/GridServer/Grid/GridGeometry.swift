import CoreGraphics
import Foundation

// MARK: - Geometry Snapshot Models

struct GridGeometryRect: Codable, Sendable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }
}

struct GridCellGeometry: Codable, Sendable, Equatable {
    let id: String
    let bounds: GridGeometryRect
    let focusedWindowID: UInt32?
    let windowIDs: [UInt32]

    enum CodingKeys: String, CodingKey {
        case id
        case bounds
        case focusedWindowID
        case windowIDs
    }

    init(id: String, bounds: GridGeometryRect, focusedWindowID: UInt32?, windowIDs: [UInt32]) {
        self.id = id
        self.bounds = bounds
        self.focusedWindowID = focusedWindowID
        self.windowIDs = windowIDs
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(bounds, forKey: .bounds)
        // Always emit focusedWindowID (as null when absent) so capture clients see a stable schema.
        try container.encode(focusedWindowID, forKey: .focusedWindowID)
        try container.encode(windowIDs, forKey: .windowIDs)
    }
}

struct GridDisplayGeometry: Codable, Sendable, Equatable {
    let uuid: String
    let displayID: UInt32
    let globalBounds: GridGeometryRect
    let visibleBounds: GridGeometryRect
    let scale: Double
    let activeSpaceID: String
    let layoutID: String
    let cells: [GridCellGeometry]
}

struct GridGeometrySnapshot: Codable, Sendable, Equatable {
    let revision: Int
    let displays: [GridDisplayGeometry]
    let borderWindowIDs: [UInt32]
    /// Display holding keyboard focus. Omitted from the JSON when no display is known to be active.
    var activeDisplayUUID: String? = nil
}

// MARK: - Monotonic Revision Counter & Change Event Broadcaster

/// Maintains a monotonically increasing geometry revision counter and broadcasts
/// lightweight `grid.geometry.changed` invalidation events via `EventBroadcaster`.
/// Revision increments and broadcasts are serialized on a private serial queue so
/// revision N+1 can never broadcast ahead of revision N.
final class GridGeometryNotifier: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.thegrid.geometry.notifier")
    private let revisionLock = NSLock()
    private var _revision: Int = 0
    private weak var eventBroadcaster: EventBroadcaster?
    private var _onEventEmitted: ((Int, String, String?) -> Void)?

    /// Optional hook invoked on the notifier's serial queue for every emitted event (used by unit tests).
    var onEventEmitted: ((Int, String, String?) -> Void)? {
        get { queue.sync { _onEventEmitted } }
        set { queue.sync { _onEventEmitted = newValue } }
    }

    init(eventBroadcaster: EventBroadcaster? = nil) {
        self.eventBroadcaster = eventBroadcaster
    }

    func setEventBroadcaster(_ broadcaster: EventBroadcaster?) {
        queue.sync {
            eventBroadcaster = broadcaster
        }
    }

    var currentRevision: Int {
        revisionLock.withLock { _revision }
    }

    /// Execute `body` under the revision lock with the current revision so callers
    /// can read or publish revision-coupled snapshots atomically with revision bumps.
    /// `body` must be fast and must NOT call back into `GridGeometryNotifier`.
    func withCurrentRevision<T>(_ body: (Int) -> T) -> T {
        revisionLock.withLock { body(_revision) }
    }

    /// Increment the geometry revision monotonically and emit a lightweight
    /// `grid.geometry.changed` event to all subscribed clients.
    /// When `beforeBroadcast` is supplied, it runs under the revision lock immediately
    /// after `_revision` increments so coupled snapshots become visible atomically with
    /// the new revision and before any broadcast fires.
    @discardableResult
    func notifyGeometryChanged(
        reason: String,
        spaceID: String? = nil,
        beforeBroadcast: ((Int) -> Void)? = nil
    ) -> Int {
        queue.sync {
            let nextRevision: Int = revisionLock.withLock {
                _revision += 1
                let rev = _revision
                beforeBroadcast?(rev)
                return rev
            }

            var payload: [String: Any] = [
                "revision": nextRevision,
                "reason": reason,
            ]
            if let spaceID, !spaceID.isEmpty {
                payload["spaceID"] = spaceID
            }

            eventBroadcaster?.sendEvent(type: "grid.geometry.changed", data: payload)
            _onEventEmitted?(nextRevision, reason, spaceID)
            return nextRevision
        }
    }
}

// MARK: - Authoritative Snapshot Builder

enum GridGeometrySnapshotBuilder {

    /// Pure deterministic builder using the exact `GridLayout` calculation path
    /// as `GridApply` (`gap: 0`, current track split ratios, effective cell/layout/settings
    /// padding, and display offset).
    static func build(
        revision: Int,
        wmState: WindowManagerState,
        spaces: [String: GridSpaceStateData],
        layouts: [String: GridLayoutDef],
        baseSpacing: Double,
        settingsPadding: GridPadding?,
        displayOffsets: [String: GridDisplayOffset],
        borderWindowIDs: [UInt32]
    ) -> GridGeometrySnapshot {
        var displaySnapshots: [GridDisplayGeometry] = []
        displaySnapshots.reserveCapacity(wmState.displays.count)

        for display in wmState.displays {
            let activeSpaceID = resolveActiveSpaceID(for: display, wmState: wmState)
            let globalRect = display.frame ?? display.visibleFrame ?? .zero
            let visibleRect = display.visibleFrame ?? display.frame ?? .zero
            let scale = Double(display.backingScaleFactor ?? 1.0)

            let spaceState = activeSpaceID.isEmpty ? nil : spaces[activeSpaceID]
            let layoutID = spaceState?.currentLayoutId ?? ""

            var cellSnapshots: [GridCellGeometry] = []
            if !layoutID.isEmpty,
               let layoutDef = layouts[layoutID],
               !LayoutBoundsPolicy.isDegenerate(visibleRect) {
                let calculated = GridLayout.calculateLayoutWithRatios(
                    layout: layoutDef,
                    screenRect: visibleRect,
                    gap: 0,
                    columnRatios: spaceState?.columnRatios,
                    rowRatios: spaceState?.rowRatios
                )

                let offset = displayOffsets[display.uuid] ?? GridDisplayOffset()

                cellSnapshots.reserveCapacity(layoutDef.cells.count)
                for cellDef in layoutDef.cells {
                    guard let bounds = GridLayout.resolvePaddedCellBounds(
                        cellID: cellDef.id,
                        calculatedLayout: calculated,
                        layout: layoutDef,
                        baseSpacing: baseSpacing,
                        settingsPadding: settingsPadding,
                        displayOffset: offset
                    ) else {
                        continue
                    }

                    let cellState = spaceState?.cells[cellDef.id]
                    let windowIDs = cellState?.windows ?? []
                    let focusedWindowID = resolveFocusedWindowID(
                        cellID: cellDef.id,
                        cellState: cellState,
                        spaceState: spaceState
                    )

                    cellSnapshots.append(GridCellGeometry(
                        id: cellDef.id,
                        bounds: GridGeometryRect(bounds),
                        focusedWindowID: focusedWindowID,
                        windowIDs: windowIDs
                    ))
                }
            }

            displaySnapshots.append(GridDisplayGeometry(
                uuid: display.uuid,
                displayID: display.displayID ?? 0,
                globalBounds: GridGeometryRect(globalRect),
                visibleBounds: GridGeometryRect(visibleRect),
                scale: scale,
                activeSpaceID: activeSpaceID,
                layoutID: layoutID,
                cells: cellSnapshots
            ))
        }

        return GridGeometrySnapshot(
            revision: revision,
            displays: displaySnapshots,
            borderWindowIDs: borderWindowIDs,
            activeDisplayUUID: wmState.metadata.activeDisplayUUID
        )
    }

    /// Async entry point used by the `grid.geometry.snapshot` RPC handler.
    static func capture(
        revision: Int,
        stateProvider: any StateProvider,
        gridState: GridState,
        gridConfig: GridConfig,
        borderWindowIDs: [UInt32]
    ) async -> GridGeometrySnapshot {
        let wmState = await stateProvider.getState()

        // Collect space states for every display's active space
        var spaceStates: [String: GridSpaceStateData] = [:]
        var neededLayoutIDs: Set<String> = []
        for display in wmState.displays {
            let sid = resolveActiveSpaceID(for: display, wmState: wmState)
            guard !sid.isEmpty else { continue }
            if let spaceState = await gridState.getSpaceReadOnly(sid) {
                spaceStates[sid] = spaceState
                if !spaceState.currentLayoutId.isEmpty {
                    neededLayoutIDs.insert(spaceState.currentLayoutId)
                }
            }
        }

        // Batch all MainActor GridConfig reads into a single hop
        struct ConfigSnapshot: Sendable {
            let layouts: [String: GridLayoutDef]
            let baseSpacing: Double
            let settingsPadding: GridPadding?
            let displayOffsets: [String: GridDisplayOffset]
        }

        let displayKeys = wmState.displays.map { ($0.uuid, $0.name ?? "") }
        let layoutIDList = Array(neededLayoutIDs)
        let config = await MainActor.run {
            var layouts: [String: GridLayoutDef] = [:]
            for lid in layoutIDList {
                if let def = try? gridConfig.getLayout(id: lid) {
                    layouts[lid] = def
                }
            }
            var offsets: [String: GridDisplayOffset] = [:]
            for (uuid, name) in displayKeys {
                offsets[uuid] = gridConfig.getDisplayOffset(uuid: uuid, name: name)
            }
            return ConfigSnapshot(
                layouts: layouts,
                baseSpacing: gridConfig.getBaseSpacing(),
                settingsPadding: gridConfig.getSettingsPadding(),
                displayOffsets: offsets
            )
        }

        return build(
            revision: revision,
            wmState: wmState,
            spaces: spaceStates,
            layouts: config.layouts,
            baseSpacing: config.baseSpacing,
            settingsPadding: config.settingsPadding,
            displayOffsets: config.displayOffsets,
            borderWindowIDs: borderWindowIDs
        )
    }

    /// Execute a snapshot capture attempt, checking the geometry revision before
    /// and after async reads and retrying up to `maxRetries` times if the revision
    /// changed mid-capture so a snapshot never mixes two revisions.
    static func captureWithRevisionCheck(
        notifier: GridGeometryNotifier?,
        maxRetries: Int = 2,
        captureAttempt: (Int) async -> GridGeometrySnapshot
    ) async -> GridGeometrySnapshot {
        let limit = max(0, maxRetries)
        var lastSnapshot: GridGeometrySnapshot?
        for attempt in 0...limit {
            let revBefore = notifier?.currentRevision ?? 0
            let candidate = await captureAttempt(revBefore)
            let revAfter = notifier?.currentRevision ?? 0
            lastSnapshot = candidate
            if revAfter == revBefore || attempt == limit {
                return candidate
            }
        }
        return lastSnapshot!
    }

    // MARK: - Helpers

    private static func resolveActiveSpaceID(
        for display: DisplayState,
        wmState: WindowManagerState
    ) -> String {
        if display.currentSpaceID != 0 {
            return String(display.currentSpaceID)
        }
        for (spaceKey, space) in wmState.spaces {
            if space.displayUUID == display.uuid && space.isActive {
                return spaceKey
            }
        }
        return ""
    }

    private static func resolveFocusedWindowID(
        cellID: String,
        cellState: GridCellStateData?,
        spaceState: GridSpaceStateData?
    ) -> UInt32? {
        guard let cellState, !cellState.windows.isEmpty else {
            return nil
        }
        if cellState.lastFocusedWid != 0 && cellState.windows.contains(cellState.lastFocusedWid) {
            return cellState.lastFocusedWid
        }
        if cellState.lastFocusedIdx >= 0 && cellState.lastFocusedIdx < cellState.windows.count {
            return cellState.windows[cellState.lastFocusedIdx]
        }
        if let spaceState,
           spaceState.focusedCell == cellID,
           spaceState.focusedWindow >= 0,
           spaceState.focusedWindow < cellState.windows.count {
            return cellState.windows[spaceState.focusedWindow]
        }
        return cellState.windows.first
    }
}
