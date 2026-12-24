import AppKit
import CoreGraphics
import Foundation

// MARK: - Focus Options

struct MoveFocusOpts: Sendable {
    var wrapAround: Bool = false
    var extend: Bool = false
    var warpMouse: Bool = false
}

// MARK: - Focus Errors

enum GridFocusError: Error, LocalizedError {
    case noLayout
    case noCellsWithWindows
    case noCellInDirection
    case noWindowsInCell(String)
    case allWindowsUnfocusable(String)
    case windowNotFound(UInt32)
    case focusFailed(UInt32)
    case cannotDetermineDisplay
    case noDisplayInDirection
    case noLayoutOnSpace(String)
    case noDisplayBounds
    case noCellsOnAdjacentDisplay
    case windowNotFocusable(UInt32, reason: String)
    // The front-process switch or the raise was issued, but accessibility could
    // not confirm the window took focus. Unlike focusFailed, something happened.
    case focusUnconfirmed(UInt32)
    // A newer focus request was made while this one was under way. This one
    // stopped without committing anything; the newer one decides the focus.
    case focusSuperseded(UInt32)

    var errorDescription: String? {
        switch self {
        case .noLayout: return "no layout applied"
        case .noCellsWithWindows: return "no cells with windows"
        case .noCellInDirection: return "no cell in direction"
        case .noWindowsInCell(let id): return "no windows in cell \(id)"
        case .allWindowsUnfocusable(let id): return "no focusable window in cell \(id)"
        case .windowNotFound(let id): return "window \(id) not found"
        case .focusFailed(let id): return "focus failed for window \(id)"
        case .cannotDetermineDisplay: return "cannot determine current display"
        case .noDisplayInDirection: return "no display in direction"
        case .noLayoutOnSpace(let id): return "no layout on space \(id)"
        case .noDisplayBounds: return "no display bounds"
        case .noCellsOnAdjacentDisplay: return "no cells on adjacent display"
        case .windowNotFocusable(let id, let reason): return "window \(id) is \(reason)"
        case .focusUnconfirmed(let id): return "focus of window \(id) was issued but could not be confirmed"
        case .focusSuperseded(let id): return "focus of window \(id) was replaced by a newer focus request"
        }
    }
}

// MARK: - Focus of one named window

// What focusWindow did with the window it was asked for.
enum WindowFocusResult: Equatable, Sendable {
    // The window is focused and the grid state is committed.
    case focused
    // The window is on a space that is not showing. The front-process switch
    // was issued and macOS is switching to that space; the grid state is
    // committed when the space is showing (confirmPendingFocus).
    case awaitingSpaceSwitch(spaceID: String)
}

// A focus waiting for its window's space to be showing.
struct PendingSpaceFocus: Equatable, Sendable {
    let windowID: UInt32
    let spaceID: String
    let warpMouse: Bool
    let createdAt: CFAbsoluteTime
    // The focus request that armed it. A newer request makes it void.
    let request: UInt64
    // How long to wait before the next try when a confirm fails.
    var retryDelay: CFAbsoluteTime
}

// MARK: - GridFocus

class GridFocus {

    // Dependencies (weak references, set via setup)
    private weak var gridState: GridState?
    private weak var gridConfig: GridConfig?
    private weak var stateProvider: (any StateProvider)?
    private weak var windowController: (any WindowController)?
    private weak var gridReconciler: GridReconciler?

    // Where the grid records a focus it made itself (focused window, active
    // space override). Separate from StateProvider, which is read-only.
    private weak var focusStateWriter: (any FocusStateWriter)?

    // Moves the cursor. A property so tests can observe the warp instead of
    // moving the real pointer.
    var warpCursor: @Sendable (CGPoint) -> Void = { point in
        CGWarpMouseCursorPosition(point)
    }

    // The clock and the timer of the waiting focus (see confirmPendingFocus).
    // Properties so tests can set the time and run a retry when they choose.
    var currentTime: @Sendable () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() }
    var scheduleConfirmRetry: @Sendable (
        _ delay: CFAbsoluteTime,
        _ retry: @escaping @Sendable () async -> Void
    ) -> Void = { delay, retry in
        Task {
            try? await Task.sleep(for: .seconds(delay))
            await retry()
        }
    }

    // Tracks recent focus attempts to detect ping-pong loops across repeated
    // focusWindowByID calls. Actor-isolated (#35): GridFocus is a plain class
    // invoked concurrently from the command path, the reconciler event path,
    // and the 300ms sweep — a bare struct field raced its backing Array.
    private let focusLoopActor = FocusLoopActor()

    // The focus waiting for a space switch, if any (see focusWindow), and the
    // number of the newest focus request. Locked: written on the command path,
    // read on the reconciler's event path and by the confirm retries.
    private let pendingLock = NSLock()
    private var pendingSpaceFocus: PendingSpaceFocus?
    private var newestFocusRequest: UInt64 = 0

    // How long a space switch may take before the pending focus is dropped. A
    // switch that never comes must not let a much later, unrelated switch to
    // that space pull focus to the window.
    static let pendingSpaceFocusTimeout: CFAbsoluteTime = 5.0

    // Wait before the first retry of a confirm that failed with the space
    // showing (the app does not list its window yet). Doubles on every retry,
    // and no retry is scheduled past pendingSpaceFocusTimeout, so there are
    // at most five.
    static let pendingConfirmFirstRetryDelay: CFAbsoluteTime = 0.1

    init() {}

    func setup(
        gridState: GridState,
        gridConfig: GridConfig,
        stateProvider: any StateProvider,
        windowController: any WindowController,
        focusStateWriter: (any FocusStateWriter)? = nil
    ) {
        self.gridState = gridState
        self.gridConfig = gridConfig
        self.stateProvider = stateProvider
        self.windowController = windowController
        self.focusStateWriter = focusStateWriter
        jlog("focus.init")
    }

    // Set reconciler after creation (circular dependency resolution)
    func setReconciler(_ reconciler: GridReconciler) {
        self.gridReconciler = reconciler
    }

    // ============================================================
    // PUBLIC API (5 methods)
    // ============================================================

    // moveFocus: move focus to adjacent cell in direction
    func moveFocus(direction: GridDirection, opts: MoveFocusOpts) async throws -> UInt32 {
        guard let gridState = gridState,
              let gridConfig = gridConfig,
              let stateProvider = stateProvider else {
            throw GridFocusError.noLayout
        }

        // Get current OS state from StateManager
        let wmState = await stateProvider.getState()
        guard let spaceID = findActiveSpaceID(wmState) else {
            throw GridFocusError.noLayout
        }

        // Get grid state for this space
        guard let spaceState = await gridState.getSpaceReadOnly(spaceID),
              !spaceState.currentLayoutId.isEmpty else {
            throw GridFocusError.noLayout
        }

        // Calculate layout bounds for current display
        let layoutDef = try await MainActor.run { try gridConfig.getLayout(id: spaceState.currentLayoutId) }
        let baseSpacing = await MainActor.run { gridConfig.getBaseSpacing() }
        let displayBounds = getDisplayBoundsForSpace(spaceID, wmState: wmState)
        let columnRatios = await gridState.getColumnRatios(spaceID: spaceID)
        let rowRatios = await gridState.getRowRatios(spaceID: spaceID)
        let calculated = GridLayout.calculateLayoutWithRatios(
            layout: layoutDef,
            screenRect: displayBounds,
            gap: baseSpacing,
            columnRatios: columnRatios,
            rowRatios: rowRatios
        )

        // Find current focused cell
        var currentCell = await gridState.getFocusedCell(spaceID: spaceID)
        if currentCell == nil {
            currentCell = findFirstCellWithWindows(spaceState)
        }
        guard let currentCell = currentCell else {
            throw GridFocusError.noCellsWithWindows
        }

        // Build live window counts for every cell on the current display
        let liveWindowIDs = Set(wmState.windows.keys.compactMap(UInt32.init))
        let allCellCounts = await cellWindowCounts(
            spaceID: spaceID,
            cellIDs: Array(calculated.cellBounds.keys),
            liveWindowIDs: liveWindowIDs
        )

        // Walk through empty cells in direction on the current display
        var targetCell = findNextNonEmptyCellInDirection(
            from: currentCell,
            direction: direction,
            cellBounds: calculated.cellBounds,
            cellWindowCounts: allCellCounts
        )

        jlog("focus.move", data: [
            "dir": direction.rawValue,
            "cell": currentCell,
            "target": targetCell ?? "none",
            "allCells": calculated.cellBounds.count
        ])

        if targetCell == nil {
            // No non-empty cell further in direction on current display —
            // try cross-display first
            do {
                let windowID = try await moveFocusCrossDisplay(
                    direction: direction,
                    wmState: wmState,
                    spaceID: spaceID,
                    currentCell: currentCell,
                    currentCellBounds: calculated.cellBounds
                )
                if opts.warpMouse {
                    let newSpaceID = findActiveSpaceIDAfterCrossDisplay(direction, wmState: wmState)
                    if let newSpaceID = newSpaceID {
                        let newFocusedCell = await gridState.getFocusedCell(spaceID: newSpaceID)
                        if let newFocusedCell = newFocusedCell {
                            let targetDisplay = findAdjacentOrOppositeDisplay(
                                currentDisplayUUID: findCurrentDisplayUUID(wmState, spaceID),
                                direction: direction,
                                displays: wmState.displays
                            )
                            if let targetDisplay = targetDisplay {
                                let (targetCellBounds, _) = try await getDisplayCells(targetDisplay)
                                warpMouseToCell(newFocusedCell, targetCellBounds)
                            }
                        }
                    }
                }
                return windowID
            } catch {
                // Cross-display failed — fall through to wrap-around
            }

            // Wrap: find non-empty cell starting from opposite edge of current display
            targetCell = findWrapNonEmptyCell(
                direction: direction,
                currentCell: currentCell,
                cellBounds: calculated.cellBounds,
                cellWindowCounts: allCellCounts
            )
        }

        guard let targetCell else {
            jlog("focus.skip_empty", data: [
                "dir": direction.rawValue,
                "cell": currentCell,
            ])
            throw GridFocusError.noCellInDirection
        }

        // Focus the target cell (updates GridState, triggers AX focus)
        let windowID = try await focusCellByID(spaceID: spaceID, cellID: targetCell)

        // Warp mouse to focused window center if requested
        if opts.warpMouse {
            warpMouseToCell(targetCell, calculated.cellBounds)
        }

        return windowID
    }

    // cycleFocus: cycle to next/prev window within focused cell
    func cycleFocus(forward: Bool) async throws -> UInt32 {
        guard let gridState = gridState,
              let stateProvider = stateProvider else {
            throw GridFocusError.noLayout
        }

        // Get current space
        let wmState = await stateProvider.getState()
        guard let spaceID = findActiveSpaceID(wmState) else {
            throw GridFocusError.noLayout
        }
        guard let spaceState = await gridState.getSpaceReadOnly(spaceID),
              !spaceState.currentLayoutId.isEmpty else {
            throw GridFocusError.noLayout
        }

        // Find focused cell
        var cellID = spaceState.focusedCell
        if cellID.isEmpty {
            guard let firstCell = findFirstCellWithWindows(spaceState) else {
                throw GridFocusError.noCellsWithWindows
            }
            cellID = firstCell
        }

        let rawCellWindows = await gridState.getCellWindows(spaceID: spaceID, cellID: cellID)

        // Prune dead windows (closed but not yet cleaned up from GridState).
        // #42: await the removeWindow BEFORE the later setFocus so setFocus
        // indexes the pruned state — a detached Task could land after setFocus,
        // which then recorded a dead/wrong successor.
        var cellWindows: [UInt32] = []
        var pruned = false
        for wid in rawCellWindows {
            if wmState.windows[String(wid)] != nil {
                cellWindows.append(wid)
                continue
            }
            await gridState.removeWindow(wid, fromSpace: spaceID)
            jlog("focus.prune", data: ["wid": wid, "cell": cellID])
            pruned = true
        }

        guard !cellWindows.isEmpty else {
            throw GridFocusError.noWindowsInCell(cellID)
        }

        if cellWindows.count == 1 {
            let windowID = cellWindows[0]
            try await focusWindowByID(windowID)
            await gridState.setFocus(spaceID: spaceID, cellID: cellID, windowIndex: 0)
            return windowID
        }

        // Calculate next/prev index (wrapping), skipping unfocusable windows.
        // Some windows (e.g. zero-size Messages helpers) pass isTileable but
        // the OS refuses to focus them, causing an infinite mismatch loop.
        let startIdx = pruned ? 0 : max(0, min(spaceState.focusedWindow, cellWindows.count - 1))
        var tryIdx = startIdx

        for _ in 0..<cellWindows.count {
            if forward {
                tryIdx = (tryIdx + 1) % cellWindows.count
            } else {
                tryIdx = (tryIdx - 1 + cellWindows.count) % cellWindows.count
            }

            let windowID = cellWindows[tryIdx]

            // Attempt AX focus. A stale/unfocusable candidate — e.g. an
            // Activity Monitor window whose cached state still reports role
            // "AXWindow" but no longer resolves via AX (logged upstream as
            // ax.fail not_in_list -> warn.focus no_ax_element) — makes
            // focusWindowByID throw focusFailed. The old code let that throw
            // propagate, aborting the whole cycle, so focus prev/next silently
            // no-oped whenever the cycle landed on the stale window first.
            // Treat it like the outside-cell mismatch below: skip to the next
            // candidate. This restores the loop's original "skip unfocusable
            // windows" intent, which the throw short-circuited.
            let attempt: CycleFocusAttempt
            do {
                attempt = .focused(try await focusWindowByID(windowID))
            } catch let error as GridFocusError {
                switch error {
                case .focusFailed, .focusUnconfirmed, .windowNotFound:
                    jlog("focus.cycle.skip", data: [
                        "wid": Int(windowID),
                        "cell": cellID,
                        "reason": "unfocusable",
                    ])
                    continue
                default:
                    throw error
                }
            }

            // Same-cell async race: the OS reported a different window as
            // focused, but that window is itself a member of this cell. This
            // happens when an appActivated notification from a prior ax.focus
            // arrives after our verification read. The first ax.focus call
            // DID take effect — accept reality, commit the requested index,
            // and stop iterating. Without this branch we'd issue extra
            // ax.focus calls that compound the race and ultimately throw a
            // spurious noWindowsInCell.
            guard GridFocus.shouldCommitFocus(
                requested: windowID,
                attempt: attempt,
                cellWindows: cellWindows
            ) else {
                // OS focused a window outside this cell — genuinely
                // unfocusable, try the next index.
                continue
            }

            if case .focused(let actual) = attempt, actual != windowID {
                jlog("focus.cycle.race", data: [
                    "requested": Int(windowID),
                    "actual": Int(actual),
                    "cell": cellID,
                ])
            }
            await gridState.setFocus(spaceID: spaceID, cellID: cellID, windowIndex: tryIdx)
            return windowID
        }

        // All windows in cell were unfocusable
        throw GridFocusError.allWindowsUnfocusable(cellID)
    }

    // detectFocusRace: pure predicate for the same-cell race branch in
    // cycleFocus. Returns true when the OS-reported actually-focused window
    // is itself a member of the cell we're cycling within — which means a
    // prior ax.focus call landed late and we should commit instead of
    // walking the rest of the list.
    static func detectFocusRace(actual: UInt32, cellWindows: [UInt32]) -> Bool {
        return cellWindows.contains(actual)
    }

    // CycleFocusAttempt: the outcome of one focusWindowByID call inside the
    // cycleFocus loop. `.failed` means the window had no resolvable AX element
    // (stale/unfocusable — focusWindowByID threw focusFailed/windowNotFound);
    // `.focused` carries the wid the OS reported as focused.
    enum CycleFocusAttempt: Equatable {
        case focused(UInt32)
        case failed
    }

    // shouldCommitFocus: pure decision for one iteration of the cycleFocus
    // loop. Returns true when the requested window's index should be committed
    // and returned; false when the loop should skip to the next candidate.
    //
    // - .failed (unfocusable / no AX element): skip. This is the fix for the
    //   stale-window no-op — a candidate that cannot be focused must not abort
    //   the cycle, it simply isn't a valid successor.
    // - .focused(actual) where actual == requested: exact success, commit.
    // - .focused(actual) where actual is another member of this cell: a
    //   same-cell late-notification race (see detectFocusRace), commit.
    // - .focused(actual) otherwise: the OS focused a window outside the cell,
    //   the requested window is genuinely unfocusable — skip.
    static func shouldCommitFocus(
        requested: UInt32,
        attempt: CycleFocusAttempt,
        cellWindows: [UInt32]
    ) -> Bool {
        switch attempt {
        case .failed:
            return false
        case .focused(let actual):
            return actual == requested
                || detectFocusRace(actual: actual, cellWindows: cellWindows)
        }
    }

    // focusCandidateOrder: the order in which a cell's windows are tried when
    // focusing the cell itself (as opposed to cycling within it). The restored
    // window comes first; the rest follow in list order, wrapping, so no
    // candidate is tried twice and none is skipped.
    //
    // Directional focus used to try only the preferred index and abort if it
    // failed. A cell holding one unfocusable window — Spotify exposes a CG
    // window with zero AX windows behind it — then dead-ended every direction:
    // once focus landed there, `focus left/right/up/down` all threw
    // focusFailed on the same wid until the user clicked something manually.
    // cycleFocus already skipped unfocusable candidates; this is the same
    // intent for the directional path.
    static func focusCandidateOrder(preferredIdx: Int, windowCount: Int) -> [Int] {
        guard windowCount > 0 else { return [] }
        let start = max(0, min(preferredIdx, windowCount - 1))
        return (0..<windowCount).map { (start + $0) % windowCount }
    }

    // focusCell: focus a specific cell by ID
    func focusCell(spaceID: String, cellID: String) async throws -> UInt32 {
        return try await focusCellByID(spaceID: spaceID, cellID: cellID)
    }

    // focusWindow: focus one specific window, wherever it is (#55).
    //
    // This is the path for a window the user named directly -- the picker --
    // rather than reached by direction. It does what directional focus does
    // for the window it lands on, in this order:
    //   1. refuse a minimized window
    //   2. focus through the WindowController port, recording the focus
    //   3. move the cell focus pointer (and with it previous-window tracking)
    //   4. override the active space when the window is on another display
    //   5. sync borders for the window's own space and display
    //   6. warp the mouse to the window when asked
    // A window outside the grid (floating) is still focused; step 3 is skipped.
    //
    // How it can end:
    //   - returns .focused: all of the above happened.
    //   - returns .awaitingSpaceSwitch: the window is on a space that is not
    //     showing and accessibility cannot see it there. The front-process
    //     switch stands; steps 2-6 run when the space is showing.
    //   - throws windowNotFound / windowNotFocusable / focusFailed: refused,
    //     nothing was raised.
    //   - throws focusUnconfirmed: a raise was issued on a showing space but
    //     could not be confirmed. Nothing is committed; state follows the OS.
    func focusWindow(_ windowID: UInt32, opts: MoveFocusOpts) async throws -> WindowFocusResult {
        try await focusNamedWindow(windowID, opts: opts, confirming: nil)
    }

    // The body of focusWindow. `confirming` is the waiting focus this call
    // confirms (see confirmPendingFocus), nil for a new request. A confirm
    // runs under the request that armed it, so a newer focus request stops it
    // before the raise and before the commit; it never waits again itself.
    private func focusNamedWindow(
        _ windowID: UInt32,
        opts: MoveFocusOpts,
        confirming: PendingSpaceFocus?
    ) async throws -> WindowFocusResult {
        guard let gridState = gridState,
              let stateProvider = stateProvider else {
            throw GridFocusError.windowNotFound(windowID)
        }

        let wmState = await stateProvider.getState()
        guard let window = wmState.windows[String(windowID)] else {
            throw GridFocusError.windowNotFound(windowID)
        }

        // Raising a minimized window does not bring it on screen, so committing
        // focus to it would leave the grid pointing at nothing. isHidden is not
        // refused: it also covers windows on a space that is not showing and
        // apps hidden with cmd-H, and activating either one shows it.
        if window.isMinimized {
            jlog("focus.window.refused", data: ["wid": Int(windowID), "reason": "minimized"])
            throw GridFocusError.windowNotFocusable(windowID, reason: "minimized")
        }

        // The window's space: where the grid tracks it, else where the OS says.
        let gridSpaceID = await gridState.findSpaceContaining(windowID: windowID)
        let targetSpaceID = gridSpaceID ?? window.spaces.first.map { String($0) }
        // Only a space currently showing on a display can be made active here.
        let targetDisplay = targetSpaceID.flatMap { spaceID in
            wmState.displays.first { String($0.currentSpaceID) == spaceID }
        }

        let request = confirming?.request ?? beginFocusRequest()

        // A new request for a window on a space that is not showing may have
        // to wait for that space. Everything the wait needs is in place BEFORE
        // the raise is issued, because the space can arrive while the raise is
        // still in flight:
        //   - the waiting entry, so that space's event finds it;
        //   - the window as the restore target of its space. StateManager
        //     raises a space's restore target right after the space event, and
        //     that must be the picked window, not the one the space had before.
        // Both are taken back below when nothing was issued.
        var waitingSpaceID: String?
        var replacedRestoreTarget: (spaceID: UInt64, windowID: UInt32?)?
        if confirming == nil, let targetSpaceID, targetDisplay == nil {
            waitingSpaceID = targetSpaceID
            armPendingSpaceFocus(PendingSpaceFocus(
                windowID: windowID,
                spaceID: targetSpaceID,
                warpMouse: opts.warpMouse,
                createdAt: currentTime(),
                request: request,
                retryDelay: GridFocus.pendingConfirmFirstRetryDelay
            ))
            if let spaceNumber = UInt64(targetSpaceID), let focusStateWriter {
                let replaced = await focusStateWriter.setSpaceRestoreTarget(spaceID: spaceNumber, windowID: windowID)
                replacedRestoreTarget = (spaceNumber, replaced)
            }
        }

        let actual: UInt32
        do {
            actual = try await focusWindowByID(windowID, request: request)
        } catch {
            guard let waitingSpaceID else { throw error }
            switch error {
            case GridFocusError.focusUnconfirmed:
                // On a space that is not showing, "could not confirm" is
                // expected: the app may not list the window until its space is
                // showing. The switch was issued and macOS is on its way
                // there, so the entry stays armed (or its space has already
                // arrived and taken it) instead of failing the request or
                // committing state blind.
                jlog("focus.window.pending", data: ["wid": Int(windowID), "space": waitingSpaceID])
                return .awaitingSpaceSwitch(spaceID: waitingSpaceID)
            case GridFocusError.focusFailed, GridFocusError.windowNotFound:
                // Nothing was issued: no switch is coming, so nothing waits
                // and the space keeps the restore target it had.
                cancelFocusRequest(request)
                if let replacedRestoreTarget {
                    await focusStateWriter?.setSpaceRestoreTarget(
                        spaceID: replacedRestoreTarget.spaceID,
                        windowID: replacedRestoreTarget.windowID
                    )
                }
            default:
                break
            }
            throw error
        }
        if let waitingSpaceID {
            // Confirmed at once: nothing to wait for.
            _ = takePendingSpaceFocus(forSpace: waitingSpaceID, request: request)
        }
        guard actual == windowID else {
            // The OS keeps handing focus to another window; state follows the
            // OS through the normal focus events, not through this request.
            throw GridFocusError.focusUnconfirmed(windowID)
        }

        if let gridSpaceID,
           let cellID = await gridState.getWindowCell(windowID: windowID, inSpace: gridSpaceID) {
            let cellWindows = await gridState.getCellWindows(spaceID: gridSpaceID, cellID: cellID)
            if let windowIndex = cellWindows.firstIndex(of: windowID) {
                await gridState.setFocus(spaceID: gridSpaceID, cellID: cellID, windowIndex: windowIndex)
            }
        }

        if let targetDisplay, let targetSpaceID {
            // Same reason as moveFocusCrossDisplay: macOS still reports the
            // source display's space as active, and the border sync at the end
            // of the action reads the active space.
            if findActiveSpaceID(wmState) != targetSpaceID {
                await focusStateWriter?.overrideActiveSpace(targetDisplay.currentSpaceID)
            }
            await gridReconciler?.syncBordersForSpace(targetSpaceID, displayUUID: targetDisplay.uuid)
        }

        if opts.warpMouse {
            warpCursor(window.frame.center)
        }

        jlog("focus.window", data: [
            "wid": Int(windowID),
            "space": targetSpaceID ?? "none",
            "inGrid": gridSpaceID != nil,
        ])
        return .focused
    }

    // confirmPendingFocus: the space a focus was waiting for is now showing.
    //
    // Runs focusWindow again for the waiting window, inside a suppressed
    // action like the command that started it. Accessibility can see the
    // window now, so this pass verifies the focus and commits the grid state,
    // borders and mouse. Does nothing when no focus waits for this space, or
    // when it waited too long.
    //
    // A confirm that fails (the app does not list the window yet) keeps the
    // focus waiting and tries again after a short, doubling delay, until it
    // succeeds, a newer focus request replaces it, or the limit is reached.
    //
    // A newer focus request wins over a confirm that is under way: the
    // confirm runs under the number of the request that armed it, and
    // focusWindowByID checks that number before the raise and again before
    // the commit.
    //
    // Returns true when the waiting focus was confirmed by this call.
    @discardableResult
    func confirmPendingFocus(
        spaceID: String,
        now: CFAbsoluteTime? = nil
    ) async -> Bool {
        guard let pending = takePendingSpaceFocus(forSpace: spaceID) else { return false }
        return await confirm(pending, now: now ?? currentTime())
    }

    // One try at confirming a waiting focus that the caller took out of
    // pendingSpaceFocus.
    private func confirm(_ pending: PendingSpaceFocus, now: CFAbsoluteTime) async -> Bool {
        let spaceID = pending.spaceID
        guard now - pending.createdAt <= GridFocus.pendingSpaceFocusTimeout else {
            jlog("focus.window.pending.expired", data: ["wid": Int(pending.windowID), "space": spaceID])
            return false
        }

        // Only while the space is showing: a retry must not pull the user back
        // to a space they have left since. The focus keeps waiting for the
        // space's next event instead.
        let wmState = await stateProvider?.getState()
        let showing = wmState?.displays.contains { String($0.currentSpaceID) == spaceID } ?? false
        guard showing else {
            armPendingSpaceFocus(pending)
            return false
        }

        let opts = MoveFocusOpts(warpMouse: pending.warpMouse)
        do {
            let result: WindowFocusResult
            if let gridReconciler {
                result = try await gridReconciler.executeAction(label: "focus.window.confirm") {
                    try await focusNamedWindow(pending.windowID, opts: opts, confirming: pending)
                }
            } else {
                result = try await focusNamedWindow(pending.windowID, opts: opts, confirming: pending)
            }
            jlog("focus.window.confirmed", data: [
                "wid": Int(pending.windowID),
                "space": spaceID,
                "ok": result == .focused,
            ])
            return result == .focused
        } catch GridFocusError.focusSuperseded {
            // A newer focus request decides the focus. Nothing was committed
            // and nothing is retried.
            jlog("focus.window.confirmed", data: [
                "wid": Int(pending.windowID),
                "space": spaceID,
                "ok": false,
                "superseded": true,
            ])
            return false
        } catch {
            // Not confirmed even with the space showing. Nothing was committed.
            let retrying = retryConfirm(of: pending)
            jlog("warn.focus", data: [
                "reason": "pending_confirm_failed",
                "wid": Int(pending.windowID),
                "space": spaceID,
                "err": error.localizedDescription,
                "retry": retrying,
            ])
            return false
        }
    }

    // Put a focus whose confirm failed back to waiting and schedule the next
    // try. Returns false, and drops the focus, when the next try would fall
    // past the limit or a newer focus request has replaced this one.
    private func retryConfirm(of pending: PendingSpaceFocus) -> Bool {
        let delay = pending.retryDelay
        guard currentTime() + delay - pending.createdAt <= GridFocus.pendingSpaceFocusTimeout else {
            jlog("focus.window.pending.expired", data: ["wid": Int(pending.windowID), "space": pending.spaceID])
            return false
        }
        var next = pending
        next.retryDelay = delay * 2
        guard armPendingSpaceFocus(next) else { return false }
        let spaceID = pending.spaceID
        let request = pending.request
        scheduleConfirmRetry(delay) { [weak self] in
            // Gone when a space event confirmed it meanwhile, or a newer focus
            // request replaced it.
            guard let self,
                  let waiting = self.takePendingSpaceFocus(forSpace: spaceID, request: request) else {
                return
            }
            _ = await self.confirm(waiting, now: self.currentTime())
        }
        return true
    }

    // Whether a focus is waiting for this space. Lets the reconciler skip the
    // confirm call on every ordinary space switch.
    func hasPendingFocus(forSpace spaceID: String) -> Bool {
        pendingLock.withLock { pendingSpaceFocus?.spaceID == spaceID }
    }

    // Start a new focus request. It replaces a focus still waiting for a
    // space switch and makes every older request void.
    private func beginFocusRequest() -> UInt64 {
        pendingLock.withLock {
            newestFocusRequest += 1
            pendingSpaceFocus = nil
            return newestFocusRequest
        }
    }

    private func isNewestFocusRequest(_ request: UInt64) -> Bool {
        pendingLock.withLock { newestFocusRequest == request }
    }

    // Take a request back that issued nothing: nothing waits for it, and a
    // confirm of it that is already under way neither commits nor retries.
    private func cancelFocusRequest(_ request: UInt64) {
        pendingLock.withLock {
            guard newestFocusRequest == request else { return }
            newestFocusRequest += 1
            pendingSpaceFocus = nil
        }
    }

    // Store a waiting focus, unless a newer request has replaced the one that
    // armed it. Returns whether it was stored.
    @discardableResult
    private func armPendingSpaceFocus(_ pending: PendingSpaceFocus) -> Bool {
        pendingLock.withLock {
            guard newestFocusRequest == pending.request else { return false }
            pendingSpaceFocus = pending
            return true
        }
    }

    // Remove and return the focus waiting for spaceID; with `request`, only
    // when that request armed it.
    private func takePendingSpaceFocus(forSpace spaceID: String, request: UInt64? = nil) -> PendingSpaceFocus? {
        pendingLock.withLock {
            guard let pending = pendingSpaceFocus, pending.spaceID == spaceID else { return nil }
            if let request, pending.request != request { return nil }
            pendingSpaceFocus = nil
            return pending
        }
    }

    // ============================================================
    // PRIVATE: Core focus mechanics
    // ============================================================

    // focusCellByID: focus a cell, restoring last-focused window
    private func focusCellByID(spaceID: String, cellID: String) async throws -> UInt32 {
        guard let gridState = gridState,
              let stateProvider = stateProvider else {
            throw GridFocusError.noLayout
        }

        // Prune dead windows before focusing.
        // #42: await the removeWindow before the later setFocus so the focus
        // index is computed against the pruned list (not a detached race).
        let wmState = await stateProvider.getState()
        let rawCellWindows = await gridState.getCellWindows(spaceID: spaceID, cellID: cellID)
        var cellWindows: [UInt32] = []
        for wid in rawCellWindows {
            if wmState.windows[String(wid)] != nil {
                cellWindows.append(wid)
                continue
            }
            await gridState.removeWindow(wid, fromSpace: spaceID)
            jlog("focus.prune", data: ["wid": wid, "cell": cellID])
        }
        guard !cellWindows.isEmpty else {
            throw GridFocusError.noWindowsInCell(cellID)
        }

        // Determine which window to focus
        // Priority: lastFocusedWid > lastFocusedIdx > first window
        let spaceState = await gridState.getSpaceReadOnly(spaceID)
        let cellState = spaceState?.cells[cellID]

        var idx = 0
        if let cellState = cellState {
            // Try lastFocusedWid first (stable across reorders)
            if cellState.lastFocusedWid != 0 {
                if let foundIdx = cellWindows.firstIndex(of: cellState.lastFocusedWid) {
                    idx = foundIdx
                } else {
                    // lastFocusedWid is not in this cell's window list --
                    // window moved to another cell/space or was pruned above.
                    // Log for diagnostics, then fall back to lastFocusedIdx.
                    jlog("focus.restore.stale", data: [
                        "wid": cellState.lastFocusedWid,
                        "cell": cellID,
                        "spaceID": spaceID,
                    ])
                    idx = max(0, min(cellState.lastFocusedIdx, cellWindows.count - 1))
                }
            } else {
                // No lastFocusedWid recorded -- use lastFocusedIdx. This is the
                // one restore path that used to resolve silently, which is why
                // a desynced index focused an arbitrary window with nothing in
                // the log to show for it. Its sibling focus.restore.stale was
                // the most useful signal available here; give this branch one
                // too.
                idx = max(0, min(cellState.lastFocusedIdx, cellWindows.count - 1))
                jlog("focus.restore.byidx", data: [
                    "idx": idx,
                    "cell": cellID,
                    "spaceID": spaceID,
                    "count": cellWindows.count,
                ])
            }
        }

        // Try the restored window first, then the cell's other windows. A
        // candidate the OS refuses to focus must not abort the whole command —
        // see focusCandidateOrder for the dead-end this fixes.
        for candidateIdx in GridFocus.focusCandidateOrder(
            preferredIdx: idx,
            windowCount: cellWindows.count
        ) {
            let windowID = cellWindows[candidateIdx]

            let attempt: CycleFocusAttempt
            do {
                attempt = .focused(try await focusWindowByID(windowID))
            } catch let error as GridFocusError {
                switch error {
                case .focusFailed, .focusUnconfirmed, .windowNotFound:
                    jlog("focus.cell.skip", data: [
                        "wid": Int(windowID),
                        "cell": cellID,
                        "reason": "unfocusable",
                    ])
                    continue
                default:
                    throw error
                }
            }

            // Same decision the cycle path uses: commit on an exact hit or a
            // same-cell late-notification race, skip when the OS focused
            // something outside this cell.
            guard GridFocus.shouldCommitFocus(
                requested: windowID,
                attempt: attempt,
                cellWindows: cellWindows
            ) else { continue }

            await gridState.setFocus(spaceID: spaceID, cellID: cellID, windowIndex: candidateIdx)
            return windowID
        }

        throw GridFocusError.allWindowsUnfocusable(cellID)
    }

    // focusWindowByID: focus a window through the WindowController port.
    //
    // Exactly one port call. A request that issued nothing throws focusFailed;
    // one that was issued but could not be confirmed throws focusUnconfirmed.
    // The check that the window really took focus, and the single raise-again
    // when another window stole it back, live inside the port
    // (WindowManipulator's steal check, FocusStealPolicy) -- this method must
    // not raise a second time (#7).
    //
    // `request` is the focus request this call belongs to; without one the
    // call starts its own. A call that was handed a request (focusWindow and
    // the confirm of a waiting focus) throws focusSuperseded when a newer
    // request exists -- checked before the raise, so it raises nothing, and
    // again before the focus is recorded, so it commits nothing.
    //
    // Returns the requested ID, or the window the OS keeps focusing instead
    // when the loop detector trips on a sustained re-steal.
    @discardableResult
    func focusWindowByID(_ windowID: UInt32, request givenRequest: UInt64? = nil) async throws -> UInt32 {
        guard let stateProvider = stateProvider,
              let windowController = windowController else {
            throw GridFocusError.windowNotFound(windowID)
        }

        // Look up window PID from StateManager
        let wmState = await stateProvider.getState()
        guard let windowState = wmState.windows[String(windowID)] else {
            throw GridFocusError.windowNotFound(windowID)
        }

        // A new focus request replaces one still waiting for a space switch.
        let request = givenRequest ?? beginFocusRequest()
        let supersedable = givenRequest != nil
        if supersedable, !isNewestFocusRequest(request) {
            throw GridFocusError.focusSuperseded(windowID)
        }

        // Own-process windows (notification panel): use NSWindow on MainActor
        // AX calls on own-process execute in-place, crashing AppKit's main-thread assertion.
        let serverPID = ProcessInfo.processInfo.processIdentifier
        if windowState.pid == serverPID {
            await MainActor.run {
                guard let nsWindow = NSApp.windows.first(where: { $0.windowNumber == Int(windowID) }) else { return }
                NSApp.activate(ignoringOtherApps: true)
                nsWindow.makeKeyAndOrderFront(nil)
            }
            jlog("ax.focus", data: ["pid": windowState.pid, "wid": windowID])
            return windowID
        }

        // Attempt 1: AX focus.
        // #21: success now reflects the real AX/CG result. A false result means
        // focus genuinely did not move — propagate it instead of pretending.
        switch await windowController.issueFocus(windowID: windowID, pid: windowState.pid) {
        case .confirmed:
            break
        case .unconfirmed:
            jlog("warn.focus", data: ["reason": "focus_unconfirmed", "wid": Int(windowID)])
            throw GridFocusError.focusUnconfirmed(windowID)
        case .notIssued:
            jlog("warn.focus", data: ["reason": "focus_returned_false", "wid": Int(windowID)])
            throw GridFocusError.focusFailed(windowID)
        }

        // A newer focus request was made while the raise was out: it decides
        // the focus, and this one must not record itself over it.
        if supersedable, !isNewestFocusRequest(request) {
            throw GridFocusError.focusSuperseded(windowID)
        }

        // #7: a successful port call is authoritative for the requested window —
        // it IS now focused. The event-fed cache (metadata.focusedWindowID) lags
        // a main-runloop round trip, so reading it here historically reported the
        // PREVIOUS window and triggered a spurious second raise. We no longer
        // double-raise off the stale cache.
        //
        // Record the focus in StateManager now, through the FocusStateWriter
        // port. The router wires that port for every focus command, so this is
        // how StateManager learns of the focus on the command path: the OS
        // focus event for it is dropped while the action suppresses
        // reconciliation, and may not fire at all.
        await focusStateWriter?.setFocusedWindow(windowID)

        // Yield one runloop tick so an in-flight appActivated notification for a
        // genuine OS focus steal (not our own lagging event) can land before the
        // loop-detection read below.
        await Task.yield()

        // Per-requested-window loop detection (#43): only used to bail out of a
        // persistent OS re-steal. The detector observes the actual cache value
        // (including the nil-actual case). On a trip we accept OS reality.
        let postState = await stateProvider.getState()
        let actualFocusedWID = postState.metadata.focusedWindowID

        // Self-match (or cache not yet updated to a *different* window): the
        // requested focus stands — return it without any retry.
        if actualFocusedWID == nil || actualFocusedWID == windowID {
            return windowID
        }

        // The cache reports a DIFFERENT window. This is either our own lagging
        // event (benign) or a real OS re-steal. Consult the per-requested-window
        // detector; a sustained loop trips and we accept reality.
        let actualWID = actualFocusedWID!
        if let trip = await focusLoopActor.observeRequested(
            requested: windowID,
            actual: actualWID,
            now: CFAbsoluteTimeGetCurrent()
        ) {
            jlog("focus.loop", data: [
                "requested": Int(windowID),
                "actual": Int(actualWID),
                "count": trip.count,
                "dur_ms": trip.durationMs,
            ])
            jlog("focus.mismatch.accept", data: [
                "requested": Int(windowID),
                "actual": Int(actualWID),
            ])
            return actualWID
        }

        // Not a sustained loop: trust our successful raise for the requested
        // window. Downstream same-cell handling (cycleFocus.detectFocusRace)
        // covers the genuine late-notification case.
        return windowID
    }

    // ============================================================
    // PRIVATE: Cross-display focus
    // ============================================================

    // moveFocusCrossDisplay: handle focus movement to adjacent display
    private func moveFocusCrossDisplay(
        direction: GridDirection,
        wmState: WindowManagerState,
        spaceID: String,
        currentCell: String,
        currentCellBounds: [String: CGRect]
    ) async throws -> UInt32 {
        guard let gridState = gridState else {
            throw GridFocusError.noLayout
        }

        // Find current display UUID
        let currentDisplayUUID = findCurrentDisplayUUID(wmState, spaceID)
        guard !currentDisplayUUID.isEmpty else {
            jlog("focus.cross.err", msg: "cannot determine display", data: ["spaceID": spaceID])
            throw GridFocusError.cannotDetermineDisplay
        }

        jlog("focus.cross.try", data: [
            "dir": direction.rawValue,
            "display": String(currentDisplayUUID.prefix(8)),
            "displays": wmState.displays.count
        ])

        // Find adjacent display in direction
        var adjacentDisplay = findAdjacentDisplay(
            currentDisplayUUID: currentDisplayUUID,
            direction: direction,
            displays: wmState.displays
        )
        if adjacentDisplay == nil {
            jlog("focus.cross.no_adjacent", data: ["dir": direction.rawValue])
            // Try opposite display for wrap-around
            adjacentDisplay = findOppositeDisplay(
                currentDisplayUUID: currentDisplayUUID,
                direction: direction,
                displays: wmState.displays
            )
        }
        guard let adjacentDisplay = adjacentDisplay else {
            jlog("focus.cross.no_display", data: ["dir": direction.rawValue])
            throw GridFocusError.noDisplayInDirection
        }

        jlog("focus.cross.found", data: [
            "target": String(adjacentDisplay.uuid.prefix(8)),
            "targetSpace": adjacentDisplay.currentSpaceID
        ])

        // Get cells on target display
        let (targetCellBounds, targetSpaceID) = try await getDisplayCells(adjacentDisplay)
        let targetSpaceIDStr = String(targetSpaceID)
        let targetSpaceState = await gridState.getSpaceReadOnly(targetSpaceIDStr)

        jlog("focus.cross.cells", data: [
            "targetSpace": targetSpaceIDStr,
            "cells": targetCellBounds.count,
            "hasState": targetSpaceState != nil
        ])

        // Get display bounds for position mapping
        let currentDisplayBounds = getDisplayBounds(currentDisplayUUID, wmState.displays)
        let targetDisplayBounds = getDisplayBounds(adjacentDisplay.uuid, wmState.displays)
        let currentBounds = currentCellBounds[currentCell] ?? .zero

        // Select ordered non-empty candidate cells: prefer last-focused if
        // populated, then closest non-empty cells by visual position
        let liveWindowIDs = Set(wmState.windows.keys.compactMap(UInt32.init))
        let targetCells = orderCrossDisplayTargetCells(
            targetSpaceState: targetSpaceState,
            targetCellBounds: targetCellBounds,
            currentCellBounds: currentBounds,
            currentDisplayBounds: currentDisplayBounds,
            targetDisplayBounds: targetDisplayBounds,
            liveWindowIDs: liveWindowIDs
        )
        guard !targetCells.isEmpty else {
            throw GridFocusError.noCellsOnAdjacentDisplay
        }

        // Focus the first candidate cell that succeeds; if a cell turns out
        // empty or unfocusable, fall back to the next non-empty cell on the
        // target display instead of aborting cross-display navigation
        var focusedCell: String?
        var focusedWindowID: UInt32?
        var lastError: Error?
        for candidateCell in targetCells {
            do {
                let wid = try await focusCellByID(spaceID: targetSpaceIDStr, cellID: candidateCell)
                focusedCell = candidateCell
                focusedWindowID = wid
                break
            } catch let error as GridFocusError {
                switch error {
                case .noWindowsInCell, .allWindowsUnfocusable:
                    lastError = error
                    continue
                default:
                    throw error
                }
            }
        }
        guard let targetCell = focusedCell, var windowID = focusedWindowID else {
            throw lastError ?? GridFocusError.noCellsOnAdjacentDisplay
        }

        // Tell StateManager the target space is now active so subsequent
        // syncBordersForCurrentSpace calls (from suppression release) use
        // the correct display. Without this, macOS metadata still reports
        // the source display as active (appActivated doesn't fire for
        // same-app cross-display focus).
        await focusStateWriter?.overrideActiveSpace(UInt64(targetSpaceID))

        // Check what the OS actually focused — AX may raise a different
        // window of the same app. Update GridState to match reality.
        let postState = await stateProvider?.getState()
        if let actualWID = postState?.metadata.focusedWindowID,
           actualWID != windowID {
            // OS focused a different window. Find it in the target cell
            // and update GridState to match.
            let cellWindows = await gridState.getCellWindows(spaceID: targetSpaceIDStr, cellID: targetCell)
            if let actualIdx = cellWindows.firstIndex(of: actualWID) {
                await gridState.setFocus(spaceID: targetSpaceIDStr, cellID: targetCell, windowIndex: actualIdx)
                windowID = actualWID
                jlog("focus.cross.corrected", data: [
                    "requested": windowID,
                    "actual": actualWID,
                ])
            }
        }

        // Explicitly sync borders for the target display.
        await gridReconciler?.syncBordersForSpace(targetSpaceIDStr, displayUUID: adjacentDisplay.uuid)

        return windowID
    }

    // ============================================================
    // PRIVATE: Display adjacency
    // ============================================================

    // findAdjacentDisplay: find display adjacent in direction
    func findAdjacentDisplay(
        currentDisplayUUID: String,
        direction: GridDirection,
        displays: [DisplayState]
    ) -> DisplayState? {
        let edgeTolerance = 5.0

        // Find current display
        guard let currentDisplay = displays.first(where: { $0.uuid == currentDisplayUUID }),
              let currentFrame = currentDisplay.visibleFrame ?? currentDisplay.frame else {
            return nil
        }

        // Collect candidate displays with their edge distances
        var candidates: [(display: DisplayState, edgeDist: Double)] = []

        for display in displays {
            if display.uuid == currentDisplayUUID { continue }
            guard let candidateFrame = display.visibleFrame ?? display.frame else { continue }

            switch direction {
            case .left:
                let edgeDist = currentFrame.minX - candidateFrame.maxX
                if currentFrame.overlapsVertically(with: candidateFrame)
                    && edgeDist > -edgeTolerance {
                    candidates.append((display, edgeDist))
                }
            case .right:
                let edgeDist = candidateFrame.minX - currentFrame.maxX
                if currentFrame.overlapsVertically(with: candidateFrame)
                    && edgeDist > -edgeTolerance {
                    candidates.append((display, edgeDist))
                }
            case .up:
                let edgeDist = currentFrame.minY - candidateFrame.maxY
                if currentFrame.overlapsHorizontally(with: candidateFrame)
                    && edgeDist > -edgeTolerance {
                    candidates.append((display, edgeDist))
                }
            case .down:
                let edgeDist = candidateFrame.minY - currentFrame.maxY
                if currentFrame.overlapsHorizontally(with: candidateFrame)
                    && edgeDist > -edgeTolerance {
                    candidates.append((display, edgeDist))
                }
            }
        }

        if candidates.isEmpty { return nil }

        // Sort by absolute edge distance (closest first), UUID tiebreaker
        candidates.sort { a, b in
            let distA = abs(a.edgeDist)
            let distB = abs(b.edgeDist)
            if distA != distB { return distA < distB }
            return a.display.uuid < b.display.uuid
        }

        return candidates[0].display
    }

    // findOppositeDisplay: find display on opposite edge for wrap-around
    func findOppositeDisplay(
        currentDisplayUUID: String,
        direction: GridDirection,
        displays: [DisplayState]
    ) -> DisplayState? {
        guard displays.count >= 2 else { return nil }
        guard let currentDisplay = displays.first(where: { $0.uuid == currentDisplayUUID }),
              let currentFrame = currentDisplay.visibleFrame ?? currentDisplay.frame else {
            return nil
        }

        var candidate: DisplayState? = nil
        var candidateValue: Double = 0

        for display in displays {
            if display.uuid == currentDisplayUUID { continue }
            guard let frame = display.visibleFrame ?? display.frame else { continue }

            switch direction {
            case .left:
                // Wrap left -> find rightmost display overlapping vertically
                if currentFrame.overlapsVertically(with: frame) {
                    let rightEdge = frame.maxX
                    if candidate == nil || rightEdge > candidateValue {
                        candidate = display
                        candidateValue = rightEdge
                    }
                }
            case .right:
                // Wrap right -> find leftmost display overlapping vertically
                if currentFrame.overlapsVertically(with: frame) {
                    if candidate == nil || frame.minX < candidateValue {
                        candidate = display
                        candidateValue = frame.minX
                    }
                }
            case .up:
                // Wrap up -> find bottommost display overlapping horizontally
                if currentFrame.overlapsHorizontally(with: frame) {
                    let bottomEdge = frame.maxY
                    if candidate == nil || bottomEdge > candidateValue {
                        candidate = display
                        candidateValue = bottomEdge
                    }
                }
            case .down:
                // Wrap down -> find topmost display overlapping horizontally
                if currentFrame.overlapsHorizontally(with: frame) {
                    if candidate == nil || frame.minY < candidateValue {
                        candidate = display
                        candidateValue = frame.minY
                    }
                }
            }
        }

        return candidate
    }

    // ============================================================
    // PRIVATE: Cell selection helpers
    // ============================================================

    // findWrapTarget: find cells on opposite edge for wrap within display
    func findWrapTarget(
        direction: GridDirection,
        currentCell: String,
        cellBounds: [String: CGRect]
    ) -> [String] {
        guard let current = cellBounds[currentCell] else { return [] }

        // Collect all cells that overlap in perpendicular axis (excluding current)
        var candidates: [String] = []
        for (cellID, bounds) in cellBounds where cellID != currentCell {
            switch direction {
            case .left, .right:
                if current.overlapsVertically(with: bounds) {
                    candidates.append(cellID)
                }
            case .up, .down:
                if current.overlapsHorizontally(with: bounds) {
                    candidates.append(cellID)
                }
            }
        }

        if candidates.isEmpty { return [] }

        // Filter to only cells at the extreme opposite edge
        switch direction {
        case .left:
            // Wrap left: keep only the rightmost cells
            let maxVal = candidates.compactMap { cellBounds[$0]?.maxX }.max() ?? 0
            candidates = candidates.filter { cellBounds[$0]?.maxX == maxVal }
        case .right:
            // Wrap right: keep only the leftmost cells
            let minVal = candidates.compactMap { cellBounds[$0]?.minX }.min() ?? 0
            candidates = candidates.filter { cellBounds[$0]?.minX == minVal }
        case .up:
            // Wrap up: keep only the bottommost cells
            let maxVal = candidates.compactMap { cellBounds[$0]?.maxY }.max() ?? 0
            candidates = candidates.filter { cellBounds[$0]?.maxY == maxVal }
        case .down:
            // Wrap down: keep only the topmost cells
            let minVal = candidates.compactMap { cellBounds[$0]?.minY }.min() ?? 0
            candidates = candidates.filter { cellBounds[$0]?.minY == minVal }
        }

        return candidates
    }

    // orderCandidatesByCloseness: sort candidate cells by center distance to the
    // current cell (closest first), with a deterministic cellID tiebreaker.
    // Feeds the #8 empty-cell skip so the nearest NON-EMPTY cell wins.
    func orderCandidatesByCloseness(
        currentCell: String,
        candidates: [String],
        cellBounds: [String: CGRect]
    ) -> [String] {
        guard let currentBounds = cellBounds[currentCell] else { return candidates }
        let currentCenter = currentBounds.center
        return candidates.sorted { a, b in
            let da = distance(cellBounds[a]?.center, currentCenter)
            let db = distance(cellBounds[b]?.center, currentCenter)
            if da != db { return da < db }
            return a < b
        }
    }

    // distance: euclidean distance, or +inf for a missing point.
    private func distance(_ p: CGPoint?, _ q: CGPoint) -> Double {
        guard let p else { return .greatestFiniteMagnitude }
        let dx = p.x - q.x
        let dy = p.y - q.y
        return sqrt(dx * dx + dy * dy)
    }

    // findNextNonEmptyCellInDirection: walk from currentCell in direction via
    // GridLayout.getAdjacentCells, stepping through empty cells (tracking
    // visited cells) to find the closest non-empty cell further in direction on
    // the same display.
    func findNextNonEmptyCellInDirection(
        from currentCell: String,
        direction: GridDirection,
        cellBounds: [String: CGRect],
        cellWindowCounts: [String: Int]
    ) -> String? {
        var visited: Set<String> = [currentCell]
        var frontier: [String] = [currentCell]

        while !frontier.isEmpty {
            var nextHopSet: Set<String> = []
            for cellID in frontier {
                let adj = GridLayout.getAdjacentCells(cellID: cellID, cellBounds: cellBounds)
                for neighbor in adj[direction] ?? [] where !visited.contains(neighbor) {
                    nextHopSet.insert(neighbor)
                }
            }
            if nextHopSet.isEmpty {
                return nil
            }

            let ordered = orderCandidatesByCloseness(
                currentCell: currentCell,
                candidates: Array(nextHopSet),
                cellBounds: cellBounds
            )
            visited.formUnion(ordered)

            if let target = selectNonEmptyCandidate(
                orderedCandidates: ordered,
                cellWindowCounts: cellWindowCounts
            ) {
                return target
            }

            frontier = ordered
        }

        return nil
    }

    // findWrapNonEmptyCell: find a non-empty wrap-around target on the current
    // display, starting from the opposite edge and stepping in direction through
    // empty cells if the opposite edge itself is empty.
    func findWrapNonEmptyCell(
        direction: GridDirection,
        currentCell: String,
        cellBounds: [String: CGRect],
        cellWindowCounts: [String: Int]
    ) -> String? {
        let edgeCandidates = findWrapTarget(
            direction: direction,
            currentCell: currentCell,
            cellBounds: cellBounds
        )
        guard !edgeCandidates.isEmpty else { return nil }

        let orderedEdge = orderCandidatesByCloseness(
            currentCell: currentCell,
            candidates: edgeCandidates,
            cellBounds: cellBounds
        )
        if let target = selectNonEmptyCandidate(
            orderedCandidates: orderedEdge,
            cellWindowCounts: cellWindowCounts
        ) {
            return target
        }

        // Opposite edge cells are all empty — walk inward in direction from the
        // opposite edge, measuring closeness to the primary opposite-edge cell.
        let anchorCell = orderedEdge[0]
        var visited: Set<String> = [currentCell]
        visited.formUnion(orderedEdge)
        var frontier = orderedEdge

        while !frontier.isEmpty {
            var nextHopSet: Set<String> = []
            for cellID in frontier {
                let adj = GridLayout.getAdjacentCells(cellID: cellID, cellBounds: cellBounds)
                for neighbor in adj[direction] ?? [] where !visited.contains(neighbor) {
                    nextHopSet.insert(neighbor)
                }
            }
            if nextHopSet.isEmpty {
                return nil
            }

            let ordered = orderCandidatesByCloseness(
                currentCell: anchorCell,
                candidates: Array(nextHopSet),
                cellBounds: cellBounds
            )
            visited.formUnion(ordered)

            if let target = selectNonEmptyCandidate(
                orderedCandidates: ordered,
                cellWindowCounts: cellWindowCounts
            ) {
                return target
            }

            frontier = ordered
        }

        return nil
    }

    // cellWindowCounts: live window count per candidate cell (for #8 skip).
    private func cellWindowCounts(
        spaceID: String,
        cellIDs: [String],
        liveWindowIDs: Set<UInt32>? = nil
    ) async -> [String: Int] {
        guard let gridState else { return [:] }
        var counts: [String: Int] = [:]
        for cellID in cellIDs {
            let windows = await gridState.getCellWindows(spaceID: spaceID, cellID: cellID)
            if let liveWindowIDs {
                counts[cellID] = windows.filter { liveWindowIDs.contains($0) }.count
            } else {
                counts[cellID] = windows.count
            }
        }
        return counts
    }

    // pickClosestCell: pick cell closest to current cell's center
    func pickClosestCell(
        currentCell: String,
        candidates: [String],
        cellBounds: [String: CGRect]
    ) -> String {
        if candidates.count <= 1 { return candidates.first ?? "" }

        guard let currentBounds = cellBounds[currentCell] else { return candidates[0] }
        let currentCenter = currentBounds.center

        var closest = candidates[0]
        var closestDist = Double.greatestFiniteMagnitude

        for cellID in candidates {
            guard let bounds = cellBounds[cellID] else { continue }
            let center = bounds.center
            let dx = center.x - currentCenter.x
            let dy = center.y - currentCenter.y
            let dist = sqrt(dx * dx + dy * dy)
            if dist < closestDist || (dist == closestDist && cellID < closest) {
                closestDist = dist
                closest = cellID
            }
        }

        return closest
    }

    // matchVisualPosition: map position from source to target display
    func matchVisualPosition(
        sourceCell: CGRect,
        sourceDisplay: CGRect,
        targetDisplay: CGRect
    ) -> CGPoint {
        let cellCenter = sourceCell.center
        let normX = sourceDisplay.width > 0
            ? (cellCenter.x - sourceDisplay.minX) / sourceDisplay.width
            : 0.5
        let normY = sourceDisplay.height > 0
            ? (cellCenter.y - sourceDisplay.minY) / sourceDisplay.height
            : 0.5
        let targetX = targetDisplay.minX + normX * targetDisplay.width
        let targetY = targetDisplay.minY + normY * targetDisplay.height
        return CGPoint(x: targetX, y: targetY)
    }

    // findClosestCellToPoint: find cell whose center is closest to point
    func findClosestCellToPoint(
        point: CGPoint,
        cellBounds: [String: CGRect]
    ) -> String {
        if cellBounds.isEmpty { return "" }

        var closestCell = ""
        var closestDist = Double.greatestFiniteMagnitude

        for (cellID, bounds) in cellBounds {
            let center = bounds.center
            let dx = center.x - point.x
            let dy = center.y - point.y
            let dist = sqrt(dx * dx + dy * dy)
            if dist < closestDist || (dist == closestDist && cellID < closestCell) {
                closestDist = dist
                closestCell = cellID
            }
        }

        return closestCell
    }

    // orderCrossDisplayTargetCells: return candidate non-empty cells on the
    // target display in priority order: previously focused cell first (if it
    // has windows), followed by remaining non-empty cells sorted by closeness
    // to the mapped visual position.
    func orderCrossDisplayTargetCells(
        targetSpaceState: GridSpaceStateData?,
        targetCellBounds: [String: CGRect],
        currentCellBounds: CGRect,
        currentDisplayBounds: CGRect,
        targetDisplayBounds: CGRect,
        liveWindowIDs: Set<UInt32>? = nil
    ) -> [String] {
        guard let targetSpace = targetSpaceState else { return [] }

        func hasWindows(_ cellID: String) -> Bool {
            guard let cellState = targetSpace.cells[cellID],
                  !cellState.windows.isEmpty else {
                return false
            }
            guard let liveWindowIDs else { return true }
            return cellState.windows.contains { liveWindowIDs.contains($0) }
        }

        var ordered: [String] = []

        // Prefer previously focused cell when it exists in the layout and has windows
        if !targetSpace.focusedCell.isEmpty,
           targetCellBounds[targetSpace.focusedCell] != nil,
           hasWindows(targetSpace.focusedCell) {
            ordered.append(targetSpace.focusedCell)
        }

        // Order remaining non-empty cells by visual position closeness
        let targetPoint = matchVisualPosition(
            sourceCell: currentCellBounds,
            sourceDisplay: currentDisplayBounds,
            targetDisplay: targetDisplayBounds
        )
        let remaining = targetCellBounds.keys.filter { cellID in
            !ordered.contains(cellID) && hasWindows(cellID)
        }
        let sortedRemaining = remaining.sorted { a, b in
            let da = distance(targetCellBounds[a]?.center, targetPoint)
            let db = distance(targetCellBounds[b]?.center, targetPoint)
            if da != db { return da < db }
            return a < b
        }
        ordered.append(contentsOf: sortedRemaining)

        return ordered
    }

    // selectCrossDisplayTargetCell: choose cell when crossing displays
    func selectCrossDisplayTargetCell(
        targetSpaceState: GridSpaceStateData?,
        targetCellBounds: [String: CGRect],
        currentCellBounds: CGRect,
        currentDisplayBounds: CGRect,
        targetDisplayBounds: CGRect,
        liveWindowIDs: Set<UInt32>? = nil
    ) -> String {
        return orderCrossDisplayTargetCells(
            targetSpaceState: targetSpaceState,
            targetCellBounds: targetCellBounds,
            currentCellBounds: currentCellBounds,
            currentDisplayBounds: currentDisplayBounds,
            targetDisplayBounds: targetDisplayBounds,
            liveWindowIDs: liveWindowIDs
        ).first ?? ""
    }

    // ============================================================
    // PRIVATE: Display/space helpers
    // ============================================================

    // getDisplayCells: calculate cell bounds for a display's active space
    func getDisplayCells(
        _ display: DisplayState
    ) async throws -> (cellBounds: [String: CGRect], spaceID: UInt64) {
        guard let gridState = gridState,
              let gridConfig = gridConfig else {
            throw GridFocusError.noLayout
        }

        let spaceID = display.currentSpaceID
        let spaceIDStr = String(spaceID)

        let layoutID = await gridState.getCurrentLayout(spaceID: spaceIDStr)
        guard !layoutID.isEmpty else {
            throw GridFocusError.noLayoutOnSpace(spaceIDStr)
        }

        let layoutDef = try await MainActor.run { try gridConfig.getLayout(id: layoutID) }
        let baseSpacing = await MainActor.run { gridConfig.getBaseSpacing() }

        guard let displayBounds = display.visibleFrame ?? display.frame else {
            throw GridFocusError.noDisplayBounds
        }

        let columnRatios = await gridState.getColumnRatios(spaceID: spaceIDStr)
        let rowRatios = await gridState.getRowRatios(spaceID: spaceIDStr)

        let calculated = GridLayout.calculateLayoutWithRatios(
            layout: layoutDef,
            screenRect: displayBounds,
            gap: baseSpacing,
            columnRatios: columnRatios,
            rowRatios: rowRatios
        )

        return (calculated.cellBounds, spaceID)
    }

    // findCurrentDisplayUUID: determine current display from space state
    func findCurrentDisplayUUID(
        _ wmState: WindowManagerState,
        _ spaceID: String
    ) -> String {
        // Match space ID to display via active space
        for display in wmState.displays {
            if String(display.currentSpaceID) == spaceID {
                return display.uuid
            }
        }
        return ""
    }

    // getDisplayBounds: get visible frame for a display UUID
    private func getDisplayBounds(
        _ displayUUID: String,
        _ displays: [DisplayState]
    ) -> CGRect {
        for display in displays {
            if display.uuid == displayUUID {
                return display.visibleFrame ?? display.frame ?? .zero
            }
        }
        return .zero
    }

    // getDisplayBoundsForSpace: get display bounds for a space ID
    func getDisplayBoundsForSpace(
        _ spaceID: String,
        wmState: WindowManagerState
    ) -> CGRect {
        let uuid = findCurrentDisplayUUID(wmState, spaceID)
        if uuid.isEmpty { return .zero }
        return getDisplayBounds(uuid, wmState.displays)
    }

    // findFirstCellWithWindows: deterministic first cell with windows
    private func findFirstCellWithWindows(
        _ spaceState: GridSpaceStateData
    ) -> String? {
        let sortedCellIDs = spaceState.cells.keys.sorted()
        for cellID in sortedCellIDs {
            if let cell = spaceState.cells[cellID], !cell.windows.isEmpty {
                return cellID
            }
        }
        return nil
    }

    // findActiveSpaceID: find the focused display's active space
    // Uses metadata.activeSpaceID which tracks the display that has focus,
    // not just any display's active space (multi-monitor has one per display).
    func findActiveSpaceID(
        _ wmState: WindowManagerState
    ) -> String? {
        if let activeSpaceID = wmState.metadata.activeSpaceID {
            return String(activeSpaceID)
        }
        // Fallback: find any active space (single-monitor case)
        for (spaceKey, space) in wmState.spaces {
            if space.isActive {
                return spaceKey
            }
        }
        return nil
    }

    // warpMouseToCell: move cursor to center of cell bounds
    private func warpMouseToCell(
        _ cellID: String,
        _ cellBounds: [String: CGRect]
    ) {
        guard let bounds = cellBounds[cellID] else { return }
        warpCursor(bounds.center)
    }

    // findActiveSpaceIDAfterCrossDisplay: find the target space for cross-display
    private func findActiveSpaceIDAfterCrossDisplay(
        _ direction: GridDirection,
        wmState: WindowManagerState
    ) -> String? {
        // After cross-display focus, the target space might not be "active" yet
        // from wmState perspective. Look for the display in direction and return its space.
        guard let activeSpaceID = findActiveSpaceID(wmState) else { return nil }
        let currentUUID = findCurrentDisplayUUID(wmState, activeSpaceID)
        guard !currentUUID.isEmpty else { return nil }

        let targetDisplay = findAdjacentOrOppositeDisplay(
            currentDisplayUUID: currentUUID,
            direction: direction,
            displays: wmState.displays
        )
        guard let targetDisplay = targetDisplay else { return nil }
        return String(targetDisplay.currentSpaceID)
    }

    // findAdjacentOrOppositeDisplay: helper combining adjacent + opposite lookup
    private func findAdjacentOrOppositeDisplay(
        currentDisplayUUID: String,
        direction: GridDirection,
        displays: [DisplayState]
    ) -> DisplayState? {
        if let adj = findAdjacentDisplay(
            currentDisplayUUID: currentDisplayUUID,
            direction: direction,
            displays: displays
        ) {
            return adj
        }
        return findOppositeDisplay(
            currentDisplayUUID: currentDisplayUUID,
            direction: direction,
            displays: displays
        )
    }
}

// MARK: - Test Helpers

extension GridFocus {

    // _test_setup: minimal wiring for tests -- injects windowController port
    // without full GridCommandRouter wiring.
    func _test_setup(
        gridState: GridState,
        stateProvider: any StateProvider,
        windowController: any WindowController
    ) {
        self.gridState = gridState
        self.stateProvider = stateProvider
        self.windowController = windowController
    }
}
