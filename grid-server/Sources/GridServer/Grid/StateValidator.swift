//
// StateValidator.swift
// GridServer
//
// Periodic and on-wake validator: removes zombie windows, deduplicates
// windows appearing in multiple spaces, and prunes stale space IDs.
//

import Foundation
import CoreGraphics
import ApplicationServices


actor StateValidator {

    // MARK: - In-Flight Slot Gate

    // Synchronous lock-protected gate so the DispatchSourceTimer callback can
    // check-and-claim the single validation slot on its GCD queue BEFORE
    // spawning a Task or calling stateProvider.getState(). Without this, a
    // slow validate() lets every 30s timer tick spawn a Task holding a full
    // WindowManagerState snapshot in the actor mailbox.
    private final class InFlightGate: @unchecked Sendable {
        private let lock = NSLock()
        private var count: Int = 0

        /// Atomically claim the slot iff idle. Used by the periodic timer.
        func tryClaim() -> Bool {
            lock.withLock {
                guard count == 0 else { return false }
                count = 1
                return true
            }
        }

        /// Mark a direct validate() call (e.g. system wake) as in-flight so
        /// periodic timer ticks skip while it runs.
        func enter() {
            lock.withLock { count += 1 }
        }

        /// Release a previously claimed or entered slot.
        func leave() {
            lock.withLock { count = max(0, count - 1) }
        }
    }

    // MARK: - Properties

    private weak var gridState: GridState?
    private weak var stateProvider: (any StateProvider)?

    // SkyLight connection for SLSGetWindowBounds liveness checks
    private let connectionID: Int32

    private var timer: DispatchSourceTimer?

    // Dedicated non-cooperative queue for blocking AXWindowOracle.windowIDs
    // calls so a beachballing app cannot stall Swift's cooperative thread pool.
    private static let axQueryQueue = DispatchQueue(
        label: "com.thegrid.statevalidator.ax",
        qos: .utility
    )

    // In-flight overlap guard (nonisolated via let on Sendable helper).
    private let inFlightGate = InFlightGate()

    // Validation interval: 30 seconds by default (injectable for tests).
    private let validationInterval: TimeInterval
    private let timerLeeway: DispatchTimeInterval

    // Injectable AX oracle for unit tests (defaults to live AXWindowOracle).
    private let axWindowIDsProvider: @Sendable (pid_t) -> Set<UInt32>?

    // Per-tick validate.start / validate.end debug logging. Off by default
    // because unconditional per-tick start/end accounted for 30.8% of server
    // logs; when false, validate.end is emitted only on ticks that prune or
    // deduplicate state.
    private let debugLogging: Bool

    // Wall clock for the srv.alive minimum-interval guard. Injectable so tests
    // can hold time still instead of depending on how fast real ticks arrive.
    private let now: @Sendable () -> TimeInterval

    // Track consecutive AX-orphan detections per window.
    // A window must be orphaned for 2+ consecutive cycles before pruning
    // to avoid false positives during transient states (app launch, window creation).
    private var axOrphanCounts: [UInt32: Int] = [:]
    private let axOrphanThreshold = 2

    // Heartbeat tick counter: increments every validation cycle (30s). Used by
    // HeartbeatScheduler to emit `srv.alive` at a 60s cadence for memory-growth
    // correlation on crashes.
    private var heartbeatTickCount: Int = 0
    private var lastHeartbeatAt: TimeInterval?

    // Paused: when true, validate(wmState:) early-returns without running any
    // prune passes. Toggled by pause()/resume() in response to system sleep
    // and screen lock/unlock events. Single Bool (not refcounted) — wake
    // unconditionally clears it via resume() in handleSystemWake.
    private var paused: Bool = false

    // Monotonic epoch bumped whenever orphan counts are reset or pause/resume
    // flips. Guards pruneAXOrphanedWindows against actor reentrancy across
    // `await getAXWindowIDs(pid:)` so a mid-pass pause or space-switch reset
    // aborts the stale pass rather than pruning or re-counting live windows.
    private var orphanResetEpoch: UInt64 = 0

    // MARK: - Initialization

    init(
        gridState: GridState,
        stateProvider: any StateProvider,
        connectionID: Int32,
        validationInterval: TimeInterval = 30.0,
        timerLeeway: DispatchTimeInterval? = nil,
        debugLogging: Bool = ProcessInfo.processInfo.environment["THEGRID_VALIDATE_DEBUG"] == "1",
        axWindowIDsProvider: (@Sendable (pid_t) -> Set<UInt32>?)? = nil,
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSinceReferenceDate }
    ) {
        self.gridState = gridState
        self.stateProvider = stateProvider
        self.connectionID = connectionID
        self.validationInterval = validationInterval
        if let timerLeeway {
            self.timerLeeway = timerLeeway
        } else {
            let leewayMs = min(5000, max(1, Int(validationInterval * 1000.0 / 6.0)))
            self.timerLeeway = .milliseconds(leewayMs)
        }
        self.debugLogging = debugLogging
        self.axWindowIDsProvider = axWindowIDsProvider ?? { AXWindowOracle.windowIDs(pid: $0) }
        self.now = now
    }

    deinit {
        timer?.cancel()
    }

    // MARK: - Public API

    // Reset AX orphan tracking for specific windows. Called when macOS
    // reassigns space IDs — windows on the affected space become temporarily
    // invisible to AX during the transition and would otherwise be pruned.
    func resetOrphanCounts(for windowIDs: [UInt32]) {
        orphanResetEpoch &+= 1
        var cleared = 0
        for wid in windowIDs {
            if axOrphanCounts.removeValue(forKey: wid) != nil {
                cleared += 1
            }
        }
        if cleared > 0 {
            jlog("validate.orphan.reset", data: [
                "cleared": cleared,
                "total": windowIDs.count,
            ])
        }
    }

    // Reset ALL AX orphan tracking. Called on system wake before validate()
    // runs so pre-sleep stale counts cannot push real, alive windows past
    // the 2-cycle prune threshold during the wake stabilization window.
    // Distinct from resetOrphanCounts(for:): this clears the entire map
    // rather than a specific subset.
    func resetAllOrphanCounts() {
        orphanResetEpoch &+= 1
        let cleared = axOrphanCounts.count
        axOrphanCounts.removeAll()
        if cleared > 0 {
            jlog("validate.orphan.reset.all", data: [
                "cleared": cleared,
            ])
        }
    }

    // pause -- mark the validator as paused. Subsequent validate(wmState:)
    // calls early-return until resume() is called. Idempotent: calling
    // pause() twice is the same as calling it once. Triggered by system
    // willSleep and screen lock events; AX queries during these states
    // return reduced window lists that cause false-positive ax_orphan
    // prunes.
    func pause() {
        if !paused {
            paused = true
            orphanResetEpoch &+= 1
            jlog("validate.pause")
        }
    }

    // resume -- clear the paused flag. Triggered by screen unlock and
    // unconditionally by system wake. Idempotent.
    func resume() {
        if paused {
            paused = false
            orphanResetEpoch &+= 1
            jlog("validate.resume")
        }
    }

    // MARK: - Test Helpers

    // peekHeartbeatTickCount: read-only accessor used by tests to verify
    // ordering (validate() increments heartbeatTickCount; observing >0
    // proves validate completed). Cheap actor read.
    func peekHeartbeatTickCount() -> Int {
        return heartbeatTickCount
    }

    // _test_seedOrphanCounts: directly populate the orphan-count map for
    // tests that exercise reset behavior without needing real AX queries.
    func _test_seedOrphanCounts(_ counts: [UInt32: Int]) {
        for (wid, n) in counts {
            axOrphanCounts[wid] = n
        }
    }

    // _test_orphanCountForWid: read the orphan count for a wid (0 if absent).
    func _test_orphanCountForWid(_ wid: UInt32) -> Int {
        return axOrphanCounts[wid] ?? 0
    }

    // _test_isPaused: read the paused flag (DW-2.5 wake-lock gating tests).
    func _test_isPaused() -> Bool {
        return paused
    }

    // _test_pruneAXOrphanedWindows: invoke the AX pruning pass directly without
    // running SLSGetWindowBounds in pruneDeadWindows (which rejects synthetic wids).
    @discardableResult
    func _test_pruneAXOrphanedWindows(wmState: WindowManagerState) async -> Int {
        return await pruneAXOrphanedWindows(wmState: wmState)
    }

    // start() -- called once from main.swift after all components are wired.
    // Creates a repeating background timer that fires validate() every 30 seconds.
    // Overlapping ticks are skipped (logged as `validate.skip.busy`) rather than
    // queued, and stateProvider.getState() is fetched only after claiming the slot.
    func start() {
        let queue = DispatchQueue(label: "com.thegrid.statevalidator", qos: .utility)
        let source = DispatchSource.makeTimerSource(queue: queue)

        source.schedule(
            deadline: .now() + validationInterval,
            repeating: validationInterval,
            leeway: timerLeeway
        )

        source.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.inFlightGate.tryClaim() else {
                jlog("validate.skip.busy")
                return
            }
            Task {
                defer { self.inFlightGate.leave() }
                guard let stateProvider = await self.stateProvider else { return }
                let wmState = await stateProvider.getState()
                await self.runValidate(wmState: wmState)
            }
        }

        timer = source
        source.resume()

        jlog("validate.timer.start", data: ["intervalSeconds": validationInterval])
    }

    // stop() -- cancel the periodic validation timer (used by tests / shutdown).
    func stop() {
        timer?.cancel()
        timer = nil
    }

    // validate(wmState:) -- called on wake and directly by tests.
    // Marks the validator busy while running so periodic timer ticks skip
    // instead of overlapping with wake validation.
    func validate(wmState: WindowManagerState) async {
        inFlightGate.enter()
        defer { inFlightGate.leave() }
        await runValidate(wmState: wmState)
    }

    // runValidate(wmState:) -- core validation pass executed under the
    // in-flight gate. Runs all four pruning/dedup passes in sequence.
    //
    // When paused (system asleep or screen locked), returns immediately
    // after emitting one `validate.skip.paused` jlog. AX queries during
    // these states return reduced window lists that previously caused
    // pruneAXOrphanedWindows to false-positive prune real windows.
    private func runValidate(wmState: WindowManagerState) async {
        if paused {
            jlog("validate.skip.paused")
            return
        }

        if debugLogging {
            jlog("validate.start")
        }

        let deadPruned = await pruneDeadWindows(wmState: wmState)
        let axPruned = await pruneAXOrphanedWindows(wmState: wmState)
        let deduped = await deduplicateWindows(wmState: wmState)
        let spacesPruned = await pruneDeadSpaces(wmState: wmState)

        let totalChanges = deadPruned + axPruned + deduped + spacesPruned
        if debugLogging || totalChanges > 0 {
            let summary: [String: Any]? = totalChanges > 0 ? [
                "dead": deadPruned,
                "axOrphan": axPruned,
                "dedup": deduped,
                "spaces": spacesPruned,
            ] : nil
            jlog("validate.end", data: summary)
        }

        // Heartbeat: emit every other tick (60s cadence at 30s validator
        // cadence), guarded by a minimum interval so rapid direct validate()
        // calls can never burst srv.alive faster than the configured cadence.
        heartbeatTickCount += 1
        if HeartbeatScheduler.shouldEmit(tickCount: heartbeatTickCount) {
            let currentTime = now()
            let minHeartbeatInterval = validationInterval * 1.5
            if lastHeartbeatAt == nil || (currentTime - lastHeartbeatAt!) >= minHeartbeatInterval {
                lastHeartbeatAt = currentTime
                jlog("srv.alive", data: [
                    "heap_mb": Int(HeapReader.readHeapMb()),
                    "focused_wid": Int(wmState.metadata.focusedWindowID ?? 0),
                    "displays": wmState.displays.count,
                    "total_wins": wmState.windows.count,
                ])
            }
        }
    }

    // MARK: - Pruning Passes

    // pruneDeadWindows -- remove windows that no longer exist in SkyLight.
    // Skips minimized windows since SLSGetWindowBounds returns success for them.
    private func pruneDeadWindows(wmState: WindowManagerState) async -> Int {
        guard let gridState else { return 0 }

        let allTrackedIDs = await gridState.getAllWindowIDs()
        var pruned = 0

        for windowID in allTrackedIDs {
            // Guard: skip minimized windows -- SLSGetWindowBounds returns success
            // for minimized windows, so we must not prune them.
            if wmState.windows[String(windowID)]?.isMinimized == true {
                continue
            }

            // Check liveness via SkyLight private API
            var bounds = CGRect.zero
            let err = SLSGetWindowBounds(connectionID, windowID, &bounds)

            if err != .success {
                // Window is dead (destroyed) -- remove from all spaces
                await gridState.removeWindowFromAllSpaces(windowID)
                pruned += 1
                jlog("validate.win.prune", data: ["wid": windowID, "reason": "dead"])
            }
        }
        return pruned
    }

    // pruneAXOrphanedWindows -- remove windows that exist in SkyLight but are
    // not in their owner app's AX window list. These are "ghost" windows: the
    // CGWindowList entry persists but the window is inaccessible via accessibility
    // APIs, so it can't be focused or manipulated.
    //
    // Uses a 2-cycle threshold to avoid false positives during transient states
    // (app launch, window animation, etc.).
    private func pruneAXOrphanedWindows(wmState: WindowManagerState) async -> Int {
        guard let gridState, !paused else { return 0 }

        let epochAtStart = orphanResetEpoch
        let allTrackedIDs = await gridState.getAllWindowIDs()
        guard !paused, orphanResetEpoch == epochAtStart else { return 0 }
        var stillOrphaned: Set<UInt32> = []

        // Spaces showing on some display right now.
        let visibleSpaces = Set(wmState.displays.map(\.currentSpaceID))

        // Group tracked windows by pid to batch AX lookups per app
        var pidToWindows: [pid_t: [UInt32]] = [:]
        for windowID in allTrackedIDs {
            if wmState.windows[String(windowID)]?.isMinimized == true {
                continue
            }
            guard let windowState = wmState.windows[String(windowID)] else { continue }
            // Some apps (kitty) leave windows on a space that isn't showing out
            // of kAXWindows. Pruning those dropped live windows from the grid,
            // e.g. while a fullscreen app covered their space, for days.
            guard Self.isOnVisibleSpace(windowSpaces: windowState.spaces, visibleSpaces: visibleSpaces) else {
                continue
            }
            pidToWindows[windowState.pid, default: []].append(windowID)
        }

        for (pid, windowIDs) in pidToWindows {
            let axWindowIDs = await getAXWindowIDs(pid: pid)
            // Abort the pass if pause/resume or an orphan-count reset
            // interleaved while suspended on off-actor AX IPC.
            guard !paused, orphanResetEpoch == epochAtStart else { return 0 }
            // If AX query failed entirely (app busy, no permission), skip — don't prune
            guard let axWindowIDs else { continue }

            for windowID in windowIDs {
                if !axWindowIDs.contains(windowID) {
                    stillOrphaned.insert(windowID)
                }
            }
        }

        // Update orphan counts: increment for still-orphaned, reset for recovered
        var newCounts: [UInt32: Int] = [:]
        for windowID in stillOrphaned {
            newCounts[windowID] = (axOrphanCounts[windowID] ?? 0) + 1
        }
        axOrphanCounts = newCounts

        // Prune windows that exceeded the threshold
        var pruned = 0
        for (windowID, count) in axOrphanCounts where count >= axOrphanThreshold {
            guard !paused, orphanResetEpoch == epochAtStart else { break }
            // An ax_orphan is not a death: SkyLight still reports bounds, the
            // owning process is alive, only AX has stopped exposing it. Keep
            // any rejection on the wid -- clearing it here is what made a
            // pruned zombie *more* adoptable on the next pass and closed the
            // adopt/prune loop.
            await gridState.removeWindowFromAllSpaces(windowID, forgetRejection: false)
            axOrphanCounts.removeValue(forKey: windowID)
            pruned += 1
            jlog("validate.win.prune", data: [
                "wid": windowID,
                "reason": "ax_orphan",
                "cycles": count,
            ])
        }
        return pruned
    }

    // isOnVisibleSpace -- whether an AX absence can be trusted for this window.
    // Unknown space membership counts as visible, so ghosts with no space are
    // still pruned.
    static func isOnVisibleSpace(windowSpaces: [UInt64], visibleSpaces: Set<UInt64>) -> Bool {
        windowSpaces.isEmpty || windowSpaces.contains(where: visibleSpaces.contains)
    }

    // axFailureMeansNoWindows -- classify a failed kAXWindows query.
    //
    // Extracted as a pure static (mirroring StateManager.shouldUseSoleWindowFallback)
    // so the distinction can be unit-tested off the AX boundary. It is the only
    // thing separating "this process genuinely owns no windows, an empty set is
    // accurate" from "the app is busy or unreachable, we know nothing" — and
    // getting it backwards makes every window of an unresponsive app look
    // orphaned, which prunes all of them after two cycles.
    //
    // true  => report an empty set; callers may treat the app's windows as absent.
    // false => report nil; callers must skip this pid and prune nothing.
    static func axFailureMeansNoWindows(_ result: AXError) -> Bool {
        return AXWindowOracle.axFailureMeansNoWindows(result)
    }

    // Get all window IDs visible via AX for a given pid on a dedicated
    // non-cooperative DispatchQueue so a beachballing app cannot stall Swift's
    // cooperative thread pool. Returns nil if the AX query fails.
    private func getAXWindowIDs(pid: pid_t) async -> Set<UInt32>? {
        let provider = axWindowIDsProvider
        return await withCheckedContinuation { continuation in
            Self.axQueryQueue.async {
                let result = provider(pid)
                continuation.resume(returning: result)
            }
        }
    }

    // deduplicateWindows -- remove windows from all-but-one space when a window
    // appears in multiple GridState spaces. Keeps the "best" space per window.
    private func deduplicateWindows(wmState: WindowManagerState) async -> Int {
        guard let gridState else { return 0 }

        // Collect all tracked windows and which spaces they appear in per GridState
        var windowSpaces: [UInt32: [String]] = [:]

        let spaceIDs = await gridState.getSpaceIDs()
        for spaceID in spaceIDs {
            let assignments = await gridState.getWindowAssignments(spaceID: spaceID)
            for (_, windowIDs) in assignments {
                for wid in windowIDs {
                    windowSpaces[wid, default: []].append(spaceID)
                }
            }
        }

        var deduped = 0
        // For each window in more than one space, keep it in the best space only
        for (wid, spaceIDsForWindow) in windowSpaces where spaceIDsForWindow.count > 1 {
            let keepSpaceID = pickBestSpace(
                wid: wid,
                spaceIDs: spaceIDsForWindow,
                wmState: wmState
            )

            for spaceID in spaceIDsForWindow where spaceID != keepSpaceID {
                await gridState.removeWindow(wid, fromSpace: spaceID)
                deduped += 1
                jlog("validate.win.dedup", data: [
                    "wid": wid,
                    "removedFrom": spaceID,
                    "keptIn": keepSpaceID,
                ])
            }
        }
        return deduped
    }

    // pruneDeadSpaces -- remove spaces from GridState that no longer exist in wmState.
    // wmState.spaces is the authoritative live set of space IDs.
    private func pruneDeadSpaces(wmState: WindowManagerState) async -> Int {
        guard let gridState else { return 0 }

        let liveSpaceIDs = Set(wmState.spaces.keys)
        let trackedSpaceIDs = await gridState.getSpaceIDs()
        // Keep an unplugged display's spaces; they migrate on reconnect.
        // Pruning them lost the layout every time a display was unplugged
        // while awake (ska: spaces 6 and 7).
        let parked = await gridState.parkedSpaceIDs(
            connectedDisplays: Set(wmState.displays.map(\.uuid))
        )

        var pruned = 0
        for spaceID in trackedSpaceIDs {
            if !liveSpaceIDs.contains(spaceID) && !parked.contains(spaceID) {
                await gridState.removeSpace(spaceID)
                pruned += 1
                jlog("validate.space.prune", data: ["spaceID": spaceID])
            }
        }
        return pruned
    }

    // MARK: - Tie-Breaking

    // pickBestSpace -- determine which space a duplicated window should live in.
    // Priority:
    //   1. Space matching the window's actual OS-reported space (from wmState.windows)
    //   2. Active space on any display (fallback)
    //   3. First in list (deterministic final fallback)
    private func pickBestSpace(
        wid: UInt32,
        spaceIDs: [String],
        wmState: WindowManagerState
    ) -> String {
        // Get the window's actual OS-reported spaces from wmState
        let osWindowSpaces: Set<UInt64>
        if let windowState = wmState.windows[String(wid)] {
            osWindowSpaces = Set(windowState.spaces)
        } else {
            osWindowSpaces = Set()
        }

        // Prefer a GridState space that matches a known OS space for this window
        for spaceID in spaceIDs {
            if let spaceIDInt = UInt64(spaceID), osWindowSpaces.contains(spaceIDInt) {
                return spaceID
            }
        }

        // Fallback: prefer the active space on any display
        for display in wmState.displays {
            let activeSpaceID = String(display.currentSpaceID)
            if spaceIDs.contains(activeSpaceID) {
                return activeSpaceID
            }
        }

        // Final fallback: first in list (arbitrary but stable within a run)
        return spaceIDs[0]
    }
}
