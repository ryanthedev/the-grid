//
// GridReconciler.swift
// GridServer
//
// Event-driven reconciler: subscribes to EventRouter, updates GridState,
// and syncs borders via SimpleBorderManager.
//

import Foundation
import CoreGraphics
import AppKit

struct PendingLaunchTarget: Sendable {
    let spaceID: String
    let cellID: String
    let createdAt: CFAbsoluteTime
    // Bundle id of the picked app, used to match the launched window before the
    // PID arrives (#31). nil for non-app launches (e.g. directory/tmux).
    var bundleID: String?
    // PID of the launched app; nil until NSWorkspace completion fires
    var pid: pid_t?
}

actor GridReconciler: StateEventHandler {

    // Lock-guarded state shared between synchronous (nonisolated) entry points
    // (acquireFence, releaseFence, beginAction, endAction, noteCrossSpaceMove,
    // setPendingLaunchTarget, etc.) and actor-isolated handlers/sweeps.
    // The lock is never held across an await.
    private final class SyncState: @unchecked Sendable {
        private let lock = NSLock()

        // Ref-counted suppression for bulk operations (layout apply, picker, terminal, focus).
        // Mirrored to FocusOwnership on every change so StateManager -- the other
        // consumer of a focus event, and the one that writes state.metadata -- can
        // decline an external focus assertion while an action owns focus. Kept as a
        // didSet rather than mirrored at each mutation site so the two cannot drift.
        private var suppressionDepth: Int = 0 {
            didSet { FocusOwnership.shared.set(depth: suppressionDepth) }
        }
        private var generationCounter = GenerationCounter()
        private var actionTokens = ActionTokenRegistry()
        private var fence = RefcountedFence(timeout: 5.0)
        private var crossMoveGrace: [UInt32: CFAbsoluteTime] = [:]
        private var pendingLaunchTarget: PendingLaunchTarget?
        private var sweepStartedAt: CFAbsoluteTime?
        private var wakeValidationTask: Task<Void, Never>?

        // Weak references wired synchronously during startup (GridCommandRouter.init)
        private weak var gridApply: GridApply?
        private weak var gridFocus: GridFocus?
        private weak var windowController: (any WindowController)?
        private weak var geometryNotifier: GridGeometryNotifier?

        var suppressionDepthValue: Int {
            lock.withLock { suppressionDepth }
        }

        var isSuppressed: Bool {
            lock.withLock { suppressionDepth > 0 }
        }

        var generation: UInt64 {
            lock.withLock { generationCounter.current }
        }

        func enterAction() {
            lock.withLock {
                suppressionDepth += 1
                generationCounter.bump()
            }
        }

        func exitAction() -> Bool {
            lock.withLock {
                suppressionDepth = max(0, suppressionDepth - 1)
                return suppressionDepth == 0
            }
        }

        func beginAction(label: String) -> (token: ActionToken, depth: Int) {
            lock.withLock {
                suppressionDepth += 1
                generationCounter.bump()
                let consumable = actionTokens.begin(label: label)
                let token = ActionToken(id: consumable.id, label: label, startTime: consumable.startTime)
                return (token, suppressionDepth)
            }
        }

        func endAction(_ token: ActionToken) -> (consumed: Bool, underflow: Bool, depth: Int) {
            lock.withLock {
                guard actionTokens.consume(id: token.id) else {
                    return (false, false, suppressionDepth)
                }
                let underflow = suppressionDepth <= 0
                suppressionDepth = max(0, suppressionDepth - 1)
                return (true, underflow, suppressionDepth)
            }
        }

        func acquireFence(_ windowID: UInt32, now: CFAbsoluteTime) -> Int {
            lock.withLock { fence.acquire(windowID, now: now) }
        }

        func releaseFence(_ windowID: UInt32) -> Int {
            lock.withLock { fence.release(windowID) }
        }

        func isFenced(_ windowID: UInt32) -> Bool {
            lock.withLock { fence.isFenced(windowID) }
        }

        func activeFencedWindows() -> Set<UInt32> {
            lock.withLock { fence.activeWindows() }
        }

        func noteCrossSpaceMove(_ windowID: UInt32, at time: CFAbsoluteTime) {
            lock.withLock { crossMoveGrace[windowID] = time }
        }

        func crossMoveMovedAt(_ windowID: UInt32) -> CFAbsoluteTime? {
            lock.withLock { crossMoveGrace[windowID] }
        }

        func clearCrossMoveGrace(_ windowID: UInt32) {
            lock.withLock { crossMoveGrace[windowID] = nil }
        }

        func setPendingLaunchTarget(_ target: PendingLaunchTarget?) {
            lock.withLock { pendingLaunchTarget = target }
        }

        func getPendingLaunchTarget() -> PendingLaunchTarget? {
            lock.withLock { pendingLaunchTarget }
        }

        func hasPendingLaunchTarget() -> Bool {
            lock.withLock { pendingLaunchTarget != nil }
        }

        func clearPendingLaunchTarget() -> Bool {
            lock.withLock {
                guard pendingLaunchTarget != nil else { return false }
                pendingLaunchTarget = nil
                return true
            }
        }

        func updatePendingLaunchTargetPID(_ pid: pid_t) -> Bool {
            lock.withLock {
                guard pendingLaunchTarget != nil else { return false }
                pendingLaunchTarget?.pid = pid
                return true
            }
        }

        func takePendingLaunchTarget() -> PendingLaunchTarget? {
            lock.withLock {
                guard let target = pendingLaunchTarget else { return nil }
                pendingLaunchTarget = nil
                return target
            }
        }

        func restorePendingLaunchTarget(_ target: PendingLaunchTarget) {
            lock.withLock {
                guard pendingLaunchTarget == nil else { return }
                pendingLaunchTarget = target
            }
        }

        func tryClaimSweep(now: CFAbsoluteTime, staleAfter: CFAbsoluteTime) -> Bool {
            lock.withLock {
                if let started = sweepStartedAt, now - started <= staleAfter {
                    return false
                }
                sweepStartedAt = now
                return true
            }
        }

        func releaseSweep(startedAt: CFAbsoluteTime) {
            lock.withLock {
                if sweepStartedAt == startedAt { sweepStartedAt = nil }
            }
        }

        func getWakeValidationTask() -> Task<Void, Never>? {
            lock.withLock { wakeValidationTask }
        }

        func setWakeValidationTask(_ task: Task<Void, Never>?) {
            lock.withLock { wakeValidationTask = task }
        }

        func setApply(_ apply: GridApply?) {
            lock.withLock { gridApply = apply }
        }

        func getApply() -> GridApply? {
            lock.withLock { gridApply }
        }

        func setFocus(_ focus: GridFocus?) {
            lock.withLock { gridFocus = focus }
        }

        func getFocus() -> GridFocus? {
            lock.withLock { gridFocus }
        }

        func setWindowController(_ controller: (any WindowController)?) {
            lock.withLock { windowController = controller }
        }

        func getWindowController() -> (any WindowController)? {
            lock.withLock { windowController }
        }

        func setGeometryNotifier(_ notifier: GridGeometryNotifier?) {
            lock.withLock { geometryNotifier = notifier }
        }

        func getGeometryNotifier() -> GridGeometryNotifier? {
            lock.withLock { geometryNotifier }
        }
    }

    private let syncState = SyncState()

    // Dedicated concurrent utility queue for blocking AX IPC (AXWindowOracle.windowIDs).
    // Keeps synchronous AXUIElementCopyAttributeValue calls off the Swift
    // cooperative thread pool and prevents a slow/beachballing PID from
    // head-of-line blocking lookups for other PIDs.
    private let axQueue = DispatchQueue(
        label: "com.thegrid.reconciler.ax",
        qos: .utility,
        attributes: .concurrent
    )

    // Bounded in-flight destruction tracking for actor reentrancy across
    // `await queryAXWindowIDs(...)` / `await refreshWindowAXProperties(...)`.
    // While any AX-querying sweep/handler is suspended (`axQueryDepth > 0`),
    // `handleWindowDestroyed` records its sequence number in `destroyedAtSeq`.
    // Once all in-flight queries finish (`axQueryDepth == 0`), the map clears.
    private var axQueryDepth: Int = 0
    private var destroyEventSeq: UInt64 = 0
    private var destroyedAtSeq: [UInt32: UInt64] = [:]

    private func wasDestroyedSince(_ seq: UInt64, windowID: UInt32) -> Bool {
        guard let destroyedSeq = destroyedAtSeq[windowID] else { return false }
        return destroyedSeq > seq
    }

    // Dependencies (set via setup)
    // Live AX window lookup, injected so the admission gate can be driven in
    // tests without a real accessibility boundary. Production wiring is
    // AXWindowOracle; see its doc comment for why adoption and pruning must
    // share one oracle.
    private var axWindowIDs: @Sendable (pid_t) -> Set<UInt32>? = {
        AXWindowOracle.windowIDs(pid: $0)
    }

    // Per-window budget for the stale-subrole requery (StaleSubrolePolicy).
    // Bounds the cost so a genuinely-AXUnknown window is not re-queried on
    // every 300ms sweep for the life of the process.
    private var subroleRequeryAttempts: [UInt32: Int] = [:]

    // Backoff for rejected windows AX will not expose. A ghost never leaves
    // rejectedWindows on its own, so without backoff it costs an AX round trip
    // per 300ms tick forever; with it, one per ~30s at steady state, which
    // still recovers a window that genuinely returns.
    private var sweepTick: UInt64 = 0
    private var axAbsentStreak: [UInt32: Int] = [:]
    private var axAbsentRetryAt: [UInt32: UInt64] = [:]
    private var lastAXAbsentSkipped: Set<UInt32> = []

    private weak var gridState: GridState?
    private weak var gridConfig: GridConfig?
    private weak var stateProvider: (any StateProvider)?
    private weak var borderRenderer: (any BorderRendering)?

    // Strong reference to StateValidator — GridReconciler is the owning reference
    // that keeps the validator (and its periodic timer) alive for process lifetime
    private var stateValidator: StateValidator?

    // Focus sweep: periodic timer that compares OS focus against GridState
    // and corrects drift from late/stale events.
    private var sweepTimer: DispatchSourceTimer?
    private let sweepInterval: TimeInterval = 0.3
    private let sweepStaleAfter: CFAbsoluteTime = 10

    // #41: windows that classified as not_standard (e.g. AXStandardWindow with no
    // fullscreen button) at creation, tracked with the timestamp first seen.
    // A later sweep re-classifies them within a grace window — apps that populate
    // window buttons slightly after creation then tile without a manual reopen.
    private var notStandardGrace: [UInt32: CFAbsoluteTime] = [:]

    // Windows whose not_standard grace expired. Adoption skips them while they
    // still classify non-standard; otherwise every action.end re-ran the create
    // path, which restarted the grace, and a floating window cycled untracked ->
    // bail -> expired forever (163 times over 8 hours for one window).
    private var notStandardExpired: Set<UInt32> = []

    // Grace span for crossMoveGrace. 5s covers the ~3s cache poll lag with
    // margin (matches the fence-timeout magnitude).
    private let crossMoveGraceSeconds: CFAbsoluteTime = 5.0

    // Timeout for pending launch target (app may take time to launch)
    private let pendingLaunchTimeout: CFAbsoluteTime = 15.0

    private nonisolated var suppressReconciliation: Bool { syncState.isSuppressed }

    // Current action generation. A handler snapshots this before an await and
    // re-reads it afterward; a change means an action ran in between.
    nonisolated var generation: UInt64 { syncState.generation }

    // Events (windowCreated/windowDestroyed) that arrived while suppressed are
    // queued here (DW-1.6, #12) instead of being dropped, then replayed in
    // arrival order when suppressionDepth returns to 0.
    private var suppressedEvents = SuppressedEventQueue()

    // Lock-state tracking (DW-2.5, #23). StateManager keeps its own copy for its
    // wake rescan; this one gates the reconciler's refreshes. Wake and
    // display refreshes that arrive while locked are held until unlock: at the
    // login screen the window list is reduced, so validating against it
    // false-positive prunes real windows (DW-2.5), and refreshing layouts from
    // it saves every cell empty.
    private var wakeDeferral = WakeDeferral()

    // _test_setScreenLocked: drive the lock flag directly in tests.
    func _test_setScreenLocked(_ locked: Bool) {
        if locked {
            wakeDeferral.lock()
        } else {
            _ = wakeDeferral.unlock()
        }
    }

    init() {}

    deinit {
        sweepTimer?.cancel()
    }

    // Run live AX window lookup off the Swift cooperative thread pool.
    private func queryAXWindowIDs(pid: pid_t) async -> Set<UInt32>? {
        let lookup = self.axWindowIDs
        return await withCheckedContinuation { continuation in
            axQueue.async {
                continuation.resume(returning: lookup(pid))
            }
        }
    }

    // Batch-query multiple PIDs concurrently on axQueue so a slow app does not
    // head-of-line block lookups for other PIDs.
    private func queryAXWindowIDs(pids: [pid_t]) async -> [pid_t: Set<UInt32>?] {
        guard !pids.isEmpty else { return [:] }
        if pids.count == 1, let only = pids.first {
            return [only: await queryAXWindowIDs(pid: only)]
        }
        let lookup = self.axWindowIDs
        let queue = self.axQueue
        return await withTaskGroup(of: (pid_t, Set<UInt32>?).self) { group in
            for pid in pids {
                group.addTask {
                    let result = await withCheckedContinuation { continuation in
                        queue.async {
                            continuation.resume(returning: lookup(pid))
                        }
                    }
                    return (pid, result)
                }
            }
            var results: [pid_t: Set<UInt32>?] = [:]
            results.reserveCapacity(pids.count)
            for await (pid, ids) in group {
                results[pid] = ids
            }
            return results
        }
    }

    // MARK: - Public API

    // Opaque token returned by beginAction, consumed by endAction.
    // Carries a unique id so endAction can consume it exactly once.
    struct ActionToken: Sendable {
        let id: UInt64
        let label: String
        let startTime: CFAbsoluteTime
    }

    // executeAction: unified lifecycle wrapper for short-lived state-mutating actions.
    //
    // Lifecycle: suppress -> execute closure -> sync borders -> unsuppress
    //
    // Parameters:
    //   label: string for logging (e.g. "focus.left", "layout.apply")
    //   syncBorders: whether to sync borders on completion (default: true).
    //     Callers that do their own border sync inside the closure pass false.
    //   body: async throwing closure containing the action's work
    //
    // Error handling: if body throws, still unsuppress and sync (borders should reflect
    // whatever partial state change happened).
    nonisolated func executeAction<T>(
        label: String,
        syncBorders: Bool = true,
        body: () async throws -> T
    ) async rethrows -> T {
        jlog("action.start", data: ["label": label])

        // 1. Suppress reconciler + bump the action generation (DW-1.7)
        syncState.enterAction()

        // 2. Execute the caller's work
        do {
            let result = try await body()

            // 3. Unsuppress
            let reachedZero = syncState.exitAction()

            // 4. At depth 0: replay any events queued during suppression (DW-1.6),
            //    then sweep + sync borders. Replay drains BEFORE border sync so the
            //    newly-adopted/removed windows are reflected.
            if reachedZero {
                await onSuppressionLifted(syncBorders: syncBorders)
            }

            jlog("action.end", data: ["label": label])
            return result

        } catch {
            // Still unsuppress on error — and still drain the suppressed queue so a
            // throwing body does not strand queued create/destroy events.
            let reachedZero = syncState.exitAction()

            if reachedZero {
                await onSuppressionLifted(syncBorders: syncBorders)
            }

            jlog("action.err", data: ["label": label, "err": "\(error)"])
            // Pair the action.start even on the failure path. Without this a
            // throwing action leaves an unmatched start, so no log analysis can
            // tell "still in flight" from "failed and exited" -- 24 unmatched
            // starts across one archived log, which is exactly the ambiguity
            // that made the focus investigation harder than it needed to be.
            jlog("action.end", data: ["label": label, "err": true])
            throw error
        }
    }

    private func onSuppressionLifted(syncBorders: Bool) async {
        await replaySuppressedEvents()
        if syncBorders {
            await sweepDisplacedWindows()
            await syncBordersForCurrentSpace()
        }
    }

    // beginAction: start a long-lived suppression session.
    // Returns an ActionToken that must be passed to endAction when the session ends.
    // Used by nudge mode where suppression spans multiple keystrokes.
    nonisolated func beginAction(label: String) -> ActionToken {
        let (token, depth) = syncState.beginAction(label: label)
        jlog("action.begin", data: ["label": label, "depth": depth])
        return token
    }

    // endAction: end a long-lived suppression session started by beginAction.
    // Decrements suppression and optionally syncs borders when depth reaches 0.
    // Consume-once (DW-1.4, #4): a token already consumed by an earlier endAction
    // is rejected here, so a racing duplicate exit cannot strip another session's
    // suppression.
    nonisolated func endAction(_ token: ActionToken, syncBorders: Bool = true) {
        let (consumed, underflow, depth) = syncState.endAction(token)
        guard consumed else {
            jlog("warn.action.end.consumed", data: ["label": token.label])
            return
        }
        if underflow {
            jlog("warn.action.end.underflow", data: ["label": token.label])
        }
        jlog("action.end", data: [
            "label": token.label,
            "depth": depth,
            "dur_ms": Int((CFAbsoluteTimeGetCurrent() - token.startTime) * 1000),
        ])
        if depth == 0 {
            Task { [weak self] in
                guard let self else { return }
                await self.onSuppressionLifted(syncBorders: syncBorders)
            }
        }
    }

    // Replay events queued while suppressed (DW-1.6, #12). Drains the queue in
    // arrival order and dispatches each create/destroy to its handler. Replaying
    // an already-gone wid is idempotent (handlers tolerate untracked windows).
    private func replaySuppressedEvents() async {
        let drained = suppressedEvents.drain()
        for entry in drained {
            switch entry.event {
            case .windowCreated(let wid):
                jlog("reconcile.suppressed.replay", data: [
                    "event": "windowCreated", "wid": Int(wid), "gen": Int(entry.generation),
                ])
                await handleWindowCreated(wid, nil)
            case .windowDestroyed(let wid):
                jlog("reconcile.suppressed.replay", data: [
                    "event": "windowDestroyed", "wid": Int(wid), "gen": Int(entry.generation),
                ])
                await handleWindowDestroyed(wid)
            }
        }
        // DW-4.8 (#12): even after replay, a windowCreated dropped during
        // suppression can leave a tileable window that StateManager knows about
        // but GridState never tiled (the create was never queued because it
        // arrived before suppression started, or its replay bailed). Adopt those
        // at depth 0 so no tileable window is silently left untracked.
        await adoptUntrackedTileables()
    }

    // Scan StateManager windows for tileables absent from every GridState cell
    // and adopt them (DW-4.8 / #12). Runs only at suppressionDepth 0.
    func adoptUntrackedTileables() async {
        guard !suppressReconciliation else { return }
        guard let gridState, let stateProvider else { return }

        let wmState = await stateProvider.getState()
        let trackedWids = Set(await gridState.getAllWindowIDs())

        // Collect candidates grouped by pid first, so the live AX check below
        // costs one query per app rather than one per window.
        var candidatesByPID: [pid_t: [(wid: UInt32, state: WindowState)]] = [:]
        for (widStr, windowState) in wmState.windows {
            guard let wid = UInt32(widStr) else { continue }
            if notStandardExpired.contains(wid) {
                // Skip only while it still classifies non-standard; once it
                // changes (app unhidden, rescan, late buttons) it is adoptable.
                if classifyWindow(window: windowState, appName: windowState.appName ?? "") != .standard {
                    continue
                }
                notStandardExpired.remove(wid)
            }
            var assignedAnywhere = trackedWids.contains(wid)
            if !assignedAnywhere {
                assignedAnywhere = await gridState.isWindowRejected(wid)
            }
            guard AdoptionPolicy.isUntrackedTileable(
                isTileable: isTileable(window: windowState),
                isAssignedAnywhere: assignedAnywhere
            ) else { continue }
            candidatesByPID[windowState.pid, default: []].append((wid, windowState))
        }

        // isTileable() above answers from cached AX properties, and role
        // latches at discovery: a window whose AX element is long gone still
        // reads as tileable forever. StateValidator prunes exactly those as
        // ax_orphan, off a *live* query -- so adopting on the cache meant the
        // two halves contradicted each other every pass. Ask the same oracle
        // the pruner asks, and abstain on the same unknowns.
        guard !candidatesByPID.isEmpty else { return }

        let destroySeqAtStart = destroyEventSeq
        axQueryDepth += 1
        defer {
            axQueryDepth -= 1
            if axQueryDepth == 0 { destroyedAtSeq.removeAll() }
        }

        let axResults = await queryAXWindowIDs(pids: Array(candidatesByPID.keys))

        // Re-check state after AX IPC suspension: suppression may have turned
        // on, or windows may have been destroyed, adopted, rejected, or changed
        // while we were suspended.
        guard !suppressReconciliation else { return }
        let currentWMState = await stateProvider.getState()
        let currentTrackedWids = Set(await gridState.getAllWindowIDs())

        var absent: [Int] = []
        for (pid, candidates) in candidatesByPID {
            guard let axWindowIDs = axResults[pid] ?? nil else {
                // Unknown, not empty: the app is busy or unreachable. Adopt
                // nothing this pass rather than guess.
                continue
            }
            for candidate in candidates {
                guard !suppressReconciliation else { return }
                guard !wasDestroyedSince(destroySeqAtStart, windowID: candidate.wid) else { continue }
                guard let freshState = currentWMState.windows[String(candidate.wid)],
                      freshState.pid == pid,
                      isTileable(window: freshState) else { continue }
                if currentTrackedWids.contains(candidate.wid) { continue }
                if await gridState.isWindowRejected(candidate.wid) { continue }
                // Re-check after the await above before mutating gridState.
                guard !wasDestroyedSince(destroySeqAtStart, windowID: candidate.wid) else { continue }

                guard axWindowIDs.contains(candidate.wid) else {
                    // Reject rather than merely skip. Candidacy already
                    // excludes rejected wids, so this makes the AX query a
                    // one-time cost instead of one per pass per ghost --
                    // adoptUntrackedTileables runs on every action.end at
                    // depth 0 (peak 8/second), not on a slow timer, and a
                    // beachballing app would otherwise block this actor for
                    // the AX timeout on a user-facing path.
                    //
                    // Safe because rejectedWindowSweep gates un-rejection on
                    // the same oracle: if AX ever exposes the window again it
                    // comes straight back. The two gates interlock.
                    await gridState.rejectWindow(candidate.wid)
                    absent.append(Int(candidate.wid))
                    continue
                }
                jlog("validate.win.untracked", data: [
                    "wid": Int(candidate.wid),
                    "app": freshState.appName ?? "unknown",
                ])
                await handleWindowCreated(candidate.wid, freshState.pid)
            }
        }

        // One aggregate line per pass; these repeat every tick for as long as a
        // ghost persists, and used to be 154 adopt/prune round trips instead.
        if !absent.isEmpty {
            jlog("validate.adopt.skip", data: [
                "reason": "ax_absent",
                "count": absent.count,
                "wids": absent.sorted(),
            ])
        }
    }

    // Fence one or more windows so OS focus events for them are dropped.
    // Called by move commands before they begin mutating state.
    // reason: logging context only (not stored).
    nonisolated func acquireFence(windowIDs: Set<UInt32>, reason: String) {
        guard !windowIDs.isEmpty else {
            jlog("warn.fence.empty", msg: "acquireFence called with empty set")
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        for windowID in windowIDs.sorted() {
            let depth = syncState.acquireFence(windowID, now: now)
            jlog("fence.acquire", data: [
                "wid": Int(windowID),
                "depth": depth,
                "reason": reason,
            ])
        }
    }

    // Release fence for specific windows. Called after border sync completes.
    // Refcounted: the window stays fenced until every overlapping acquire has
    // released (depth 0). Releasing an unheld window is a logged no-op.
    nonisolated func releaseFence(windowIDs: Set<UInt32>) {
        for windowID in windowIDs.sorted() {
            let depth = syncState.releaseFence(windowID)
            jlog("fence.release", data: [
                "wid": Int(windowID),
                "depth": depth,
            ])
        }
    }

    // FIX 1 / DW-D2: record a deliberate cross-space move so the displaced
    // sweep exempts this window until the SLS space query catches up. Called
    // synchronously from GridWindowMove.moveWindowCrossDisplay after the move
    // succeeds (mirrors acquireFence). Guarded by syncState's lock.
    nonisolated func noteCrossSpaceMove(_ windowID: UInt32) {
        syncState.noteCrossSpaceMove(windowID, at: CFAbsoluteTimeGetCurrent())
    }

    nonisolated func setPendingLaunchTarget(_ target: PendingLaunchTarget?) {
        syncState.setPendingLaunchTarget(target)
        if let target {
            jlog("reconcile.pending.set", data: ["spaceID": target.spaceID, "cellID": target.cellID])
        }
    }

    // Clear an armed pending target after a failed launch (#31). Without this a
    // silently-failed picker launch (uninstalled / stale app) leaves the target
    // armed for the full 15s timeout, guaranteed to hijack the next unrelated
    // window the user opens.
    nonisolated func clearPendingLaunchTarget(reason: String) {
        guard syncState.clearPendingLaunchTarget() else { return }
        jlog("warn.pick.launch_fail", data: ["reason": reason])
    }

    // Update the PID on the live pending target once NSWorkspace fires its completion.
    // No-op if the target was already consumed (nil) by the time PID arrives.
    nonisolated func updatePendingLaunchTargetPID(_ pid: pid_t) {
        guard syncState.updatePendingLaunchTargetPID(pid) else { return }
        jlog("reconcile.pending.pid", data: ["pid": pid])
    }

    nonisolated func setApply(_ apply: GridApply) {
        syncState.setApply(apply)
    }

    nonisolated func setFocus(_ focus: GridFocus) {
        syncState.setFocus(focus)
    }

    nonisolated func setWindowController(_ controller: any WindowController) {
        syncState.setWindowController(controller)
    }

    nonisolated func setGeometryNotifier(_ notifier: GridGeometryNotifier?) {
        syncState.setGeometryNotifier(notifier)
    }

    func setValidator(_ validator: StateValidator) {
        self.stateValidator = validator
    }

    // awaitWakeCompletion
    //
    // Called by GridCommandRouter before processing any command.
    // If wake validation is in progress, suspends the caller until it finishes.
    // Fast path (common case): wakeValidationTask is nil, returns immediately.
    nonisolated func awaitWakeCompletion() async {
        let task = syncState.getWakeValidationTask()
        await task?.value
    }

    // Check if a window is currently fenced (not expired).
    // Lazily cleans up expired entries.
    private nonisolated func isWindowFenced(_ windowID: UInt32) -> Bool {
        syncState.isFenced(windowID)
    }

    // isCellMateOfFencedWindow: returns true if windowID shares a cell (in any
    // space) with at least one currently-active fenced window.
    // Called only after isWindowFenced returns false, so windowID itself is not
    // fenced. Uses RefcountedFence.activeWindows for the non-expired set.
    // Returns false immediately when no window is fenced (the common case).
    private func isCellMateOfFencedWindow(_ windowID: UInt32) async -> Bool {
        guard let gridState else { return false }

        // Collect active (non-expired) fenced window IDs.
        let activeFencedIDs = syncState.activeFencedWindows()

        // Fast path: no active fences (normal operation outside of moves).
        if activeFencedIDs.isEmpty { return false }

        // For each space, check whether windowID and any fenced window share a cell.
        let spaceIDs = await gridState.getSpaceIDs()

        for spaceID in spaceIDs {
            guard let cellID = await gridState.getWindowCell(windowID: windowID, inSpace: spaceID) else {
                continue
            }

            let cellWindows = await gridState.getCellWindows(spaceID: spaceID, cellID: cellID)

            for cellWID in cellWindows where activeFencedIDs.contains(cellWID) {
                return true
            }
        }

        return false
    }

    // Store references, register with EventRouter
    func setup(
        gridState: GridState,
        gridConfig: GridConfig,
        stateProvider: any StateProvider,
        borderRenderer: any BorderRendering
    ) {
        self.gridState = gridState
        self.gridConfig = gridConfig
        self.stateProvider = stateProvider
        self.borderRenderer = borderRenderer

        Task {
            await EventRouter.shared.register(self)
        }

        startSweepTimer()
        jlog("reconcile.init")
    }

    // MARK: - Focus Sweep

    // Start the periodic focus sweep timer.
    // Fires every 300ms on a utility queue; the actual work hops to the
    // reconciler's context via Task.
    private func startSweepTimer() {
        let queue = DispatchQueue(label: "com.thegrid.focussweep", qos: .userInteractive)
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(
            deadline: .now() + sweepInterval,
            repeating: sweepInterval,
            leeway: .milliseconds(50)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let claimed = self.syncState.tryClaimSweep(now: now, staleAfter: self.sweepStaleAfter)
            guard claimed else { return }
            Task {
                defer {
                    // A stale sweep finishing late must not clear a newer claim.
                    self.syncState.releaseSweep(startedAt: now)
                }
                await self.focusSweep()
                await self.rejectedWindowSweep()
                await self.notStandardGraceSweep()
            }
        }
        sweepTimer = source
        source.resume()
        jlog("sweep.timer.start", data: ["intervalMs": Int(sweepInterval * 1000)])
    }

    // Compare OS-level focused window against GridState focus.
    // If they diverge, correct GridState and sync borders.
    private func focusSweep() async {
        // Skip during suppressed actions — the action owns focus
        guard !suppressReconciliation else { return }
        guard let gridState, let stateProvider else { return }

        // #13: snapshot the action generation BEFORE the awaits below. If an
        // action begins while the sweep is suspended, this changes and the
        // sweep's read is stale — bail before writing a reverted focus.
        let genAtStart = generation

        let wmState = await stateProvider.getState()
        guard let osWindowID = wmState.metadata.focusedWindowID, osWindowID != 0 else { return }

        // Resolve which display/space the OS-focused window is on
        guard let spaceID = await gridState.findSpaceContaining(windowID: osWindowID) else { return }

        // Compare against GridState's focused window for that space
        let gridFocusedWID = await gridState.getFocusedWindow(spaceID: spaceID)
        guard gridFocusedWID != osWindowID else { return }

        // Mismatch — correct GridState
        let cellID = await gridState.getWindowCell(windowID: osWindowID, inSpace: spaceID)
        guard let cellID else { return }

        let cellWindows = await gridState.getCellWindows(spaceID: spaceID, cellID: cellID)
        let windowIndex = cellWindows.firstIndex(of: osWindowID) ?? 0

        // #13: re-check the guard immediately before the write. Skip if a move
        // fenced this window (or a cell-mate), if an action began mid-sweep
        // (generation changed), or if suppression turned on. Without this the
        // sweep reverts focus to the pre-move window ~0-300ms after a command.
        let osWindowFenced = isWindowFenced(osWindowID)
        let cellMateFenced = osWindowFenced ? false : await isCellMateOfFencedWindow(osWindowID)
        guard shouldSweepCorrect(
            osWindowFenced: osWindowFenced,
            cellMateFenced: cellMateFenced,
            genAtStart: genAtStart,
            genNow: generation,
            suppressed: suppressReconciliation
        ) else {
            jlog("sweep.skip", data: [
                "osWid": osWindowID,
                "fenced": osWindowFenced || cellMateFenced,
                "genChanged": genAtStart != generation,
            ])
            return
        }

        await gridState.setFocus(spaceID: spaceID, cellID: cellID, windowIndex: windowIndex)

        // Find display for this space and sync borders
        let displayUUID = findDisplayUUIDForSpace(spaceID, from: wmState)
            ?? findCurrentDisplayUUID(from: wmState)
        guard let displayUUID else { return }

        await borderRenderer?.updateFocus(
            newFocusedWindow: osWindowID,
            displayUUID: displayUUID
        )
        await syncBordersForSpace(spaceID, displayUUID: displayUUID)

        jlog("sweep.correct", data: [
            "osWid": osWindowID,
            "gridWid": gridFocusedWID,
            "cell": cellID,
            "space": spaceID,
        ])
    }

    // Re-check rejected windows that may now be tileable.
    // Catches apps (Chrome, Ghostty) that create phantom 0x0 windows at launch
    // then fill in real dimensions without firing AX move/resize notifications.
    private func rejectedWindowSweep() async {
        guard !suppressReconciliation else { return }
        guard let gridState, let stateProvider else { return }

        let rejected = await gridState.getRejectedWindows()
        guard !rejected.isEmpty else { return }

        let wmState = await stateProvider.getState()

        // Batch the live AX check per pid, not per window. This sweep runs on a
        // 300ms timer and rejectedWindows has held ~900 entries, so a per-window
        // query would be hundreds of blocking AX IPCs per tick on this actor.
        var candidates: [(wid: UInt32, state: WindowState)] = []
        // Windows rejected on a cached subrole that may since have settled.
        var staleSubrole: [(wid: UInt32, state: WindowState)] = []
        sweepTick &+= 1
        for wid in rejected {
            guard let windowState = wmState.windows[String(wid)] else { continue }
            // A window AX has repeatedly refused to expose is in backoff. Without
            // this a ghost never leaves rejectedWindows -- SLS still reports its
            // bounds so it is never pruned as dead, and its cached role is
            // latched tileable -- so it would cost an AX query and a log line on
            // every 300ms tick for the life of the process.
            if let retryAt = axAbsentRetryAt[wid], sweepTick < retryAt { continue }
            if isTileable(window: windowState) {
                candidates.append((wid, windowState))
            } else if StaleSubrolePolicy.looksStale(
                role: windowState.role,
                subrole: windowState.subrole,
                width: windowState.frame.width,
                height: windowState.frame.height,
                minDimension: minTileableDimension
            ), StaleSubrolePolicy.shouldRetry(attempts: subroleRequeryAttempts[wid] ?? 0) {
                staleSubrole.append((wid, windowState))
            }
        }
        guard !candidates.isEmpty || !staleSubrole.isEmpty else { return }

        let destroySeqAtStart = destroyEventSeq
        axQueryDepth += 1
        defer {
            axQueryDepth -= 1
            if axQueryDepth == 0 { destroyedAtSeq.removeAll() }
        }

        // Collect unique PIDs and query AX concurrently across PIDs so a slow
        // app does not head-of-line block other PIDs.
        var uniquePIDs: [pid_t] = []
        var seenPIDs: Set<pid_t> = []
        for candidate in candidates + staleSubrole where seenPIDs.insert(candidate.state.pid).inserted {
            uniquePIDs.append(candidate.state.pid)
        }
        let rawAXByPID = await queryAXWindowIDs(pids: uniquePIDs)
        var axByPID: [pid_t: AXLookup] = [:]
        axByPID.reserveCapacity(rawAXByPID.count)
        for (pid, ids) in rawAXByPID {
            axByPID[pid] = AXLookup(ids)
        }

        // Re-check live state after the AX IPC suspension so windows destroyed
        // or changed mid-flight do not repopulate actor bookkeeping maps.
        guard !suppressReconciliation else { return }
        var currentRejected = await gridState.getRejectedWindows()
        var currentWMState = await stateProvider.getState()

        // Re-query the latched subrole for windows AX still exposes. Safe to do
        // here and nowhere else: these windows are already rejected, so a
        // refresh can only add one back, never drop one that tiles today.
        var recovered: [Int] = []
        for (wid, windowState) in staleSubrole {
            guard !suppressReconciliation else { return }
            guard axByPID[windowState.pid]?.exposes(wid) == true else { continue }
            guard !wasDestroyedSince(destroySeqAtStart, windowID: wid),
                  currentRejected.contains(wid),
                  let currentWin = currentWMState.windows[String(wid)],
                  currentWin.pid == windowState.pid else { continue }
            subroleRequeryAttempts[wid, default: 0] += 1
            guard let fresh = await stateProvider.refreshWindowAXProperties(wid) else { continue }
            // Re-check after refreshWindowAXProperties suspension before mutating.
            guard !wasDestroyedSince(destroySeqAtStart, windowID: wid),
                  await gridState.isWindowRejected(wid) else { continue }
            guard isTileable(window: fresh) else { continue }
            subroleRequeryAttempts.removeValue(forKey: wid)
            recovered.append(Int(wid))
            candidates.append((wid, fresh))
            currentWMState.windows[String(wid)] = fresh
        }
        if !recovered.isEmpty {
            jlog("sweep.subrole.recovered", data: ["count": recovered.count, "wids": recovered.sorted()])
        }

        if !staleSubrole.isEmpty {
            guard !suppressReconciliation else { return }
            currentRejected = await gridState.getRejectedWindows()
            currentWMState = await stateProvider.getState()
        }

        var skipped: Set<UInt32> = []
        for (wid, windowState) in candidates {
            guard !suppressReconciliation else { return }
            guard !wasDestroyedSince(destroySeqAtStart, windowID: wid),
                  currentRejected.contains(wid),
                  let currentWin = currentWMState.windows[String(wid)],
                  currentWin.pid == windowState.pid,
                  isTileable(window: currentWin) else { continue }

            // Same cached-role hazard as adoption: un-rejecting on the cache
            // is a second door into the adopt/prune loop.
            guard axByPID[windowState.pid]?.exposes(wid) == true else {
                skipped.insert(wid)
                let streak = (axAbsentStreak[wid] ?? 0) + 1
                axAbsentStreak[wid] = streak
                axAbsentRetryAt[wid] = sweepTick &+ SweepBackoffPolicy.delayTicks(streak: streak)
                continue
            }
            // Re-check rejection right before unrejecting in case an earlier
            // candidate's await allowed another task to destroy/unreject wid.
            guard await gridState.isWindowRejected(wid),
                  !wasDestroyedSince(destroySeqAtStart, windowID: wid) else { continue }
            axAbsentStreak.removeValue(forKey: wid)
            axAbsentRetryAt.removeValue(forKey: wid)
            lastAXAbsentSkipped.remove(wid)

            await gridState.unrejectWindow(wid)
            jlog("sweep.unrejected", data: [
                "wid": wid,
                "w": currentWin.frame.width,
                "h": currentWin.frame.height,
            ])

            if syncState.hasPendingLaunchTarget() {
                await handlePendingLaunchWindow(wid, currentWin.pid)
            } else {
                await handleWindowCreated(wid, currentWin.pid)
            }
        }

        // Log a window once when it becomes AX-absent, not per tick. This runs
        // every 300ms and a ghost persists indefinitely. Comparing each tick's
        // skipped set was not enough: ghosts on different backoff schedules are
        // skipped on different ticks, so the set alternated and logged every
        // time (52k lines, a quarter of one machine's log). A wid stays in the
        // logged set until it recovers above or is destroyed.
        let liveSkipped = skipped.filter { !wasDestroyedSince(destroySeqAtStart, windowID: $0) }
        let newlyAbsent = liveSkipped.subtracting(lastAXAbsentSkipped)
        lastAXAbsentSkipped.formUnion(liveSkipped)
        if !newlyAbsent.isEmpty {
            jlog("sweep.unreject.skip", data: [
                "reason": "ax_absent",
                "count": lastAXAbsentSkipped.count,
                "wids": newlyAbsent.sorted().prefix(20).map { Int($0) },
            ])
        }
    }

    // #41: re-evaluate windows that classified as not_standard at creation.
    // Within the grace window, re-run handleWindowCreated (which re-classifies
    // against the now-populated AX state) so a slow-button window tiles without
    // a manual reopen. Past the grace window, drop the entry and give up.
    func notStandardGraceSweep() async {
        guard !suppressReconciliation else { return }
        guard !notStandardGrace.isEmpty else { return }
        guard let stateProvider else { return }

        let now = CFAbsoluteTimeGetCurrent()
        // Snapshot keys so re-classification can mutate the map underneath us.
        for (wid, firstSeen) in notStandardGrace {
            if !NotStandardGracePolicy.shouldReevaluate(now: now, firstSeen: firstSeen) {
                notStandardGrace[wid] = nil
                notStandardExpired.insert(wid)
                jlog("reconcile.not_standard.expired", data: ["wid": Int(wid)])
                continue
            }
            // Re-query AX so classification runs against LIVE state, not the
            // stale snapshot (#41). The fullscreen-button query can race window
            // creation and cache hasFullscreenButton=false, which classifyWindow
            // reads as a floating PIP; once the query un-races the fresh state
            // classifies standard.
            guard let windowState = await stateProvider.refreshWindowAXProperties(wid) else {
                // Window gone or AX element unresolvable — drop the grace entry.
                notStandardGrace[wid] = nil
                jlog("reconcile.not_standard.refresh_gone", data: ["wid": Int(wid)])
                continue
            }
            // Re-check suppression after AX IPC suspension before mutating or adopting
            guard !suppressReconciliation else { return }
            let appName = windowState.appName ?? ""
            let category = classifyWindow(window: windowState, appName: appName)
            guard category == .standard else { continue }
            // Now standard — clear the entry and route through the create path.
            notStandardGrace[wid] = nil
            jlog("reconcile.not_standard.reeval", data: ["wid": Int(wid), "app": appName])
            await handleWindowCreated(wid, windowState.pid)
        }
    }

    // MARK: - StateEventHandler

    func handle(_ event: StateEvent, context: EventContext) async throws {
        // Focus events handle suppression/fencing internally
        if case .focusChanged(let focusState) = event {
            await handleFocusChanged(focusState)
            return
        }

        // Check pending launch target for windowCreated BEFORE suppression guard.
        // Picker-launched windows must be claimed even during move suppression.
        if case .windowCreated(let windowID, let pid) = event {
            if syncState.hasPendingLaunchTarget() {
                await handlePendingLaunchWindow(windowID, pid)
                return
            }
        }

        // Space ID reassignment must always be processed — it affects GridState
        // integrity and cannot wait for suppression to end.
        if case .spaceIDReassigned(let oldSpaceID, let newSpaceID, let displayUUID) = event {
            await handleSpaceIDReassigned(
                oldSpaceID: oldSpaceID,
                newSpaceID: newSpaceID,
                displayUUID: displayUUID
            )
            return
        }

        // A focus waiting for this space (a window picked on a space that was
        // not showing, #55) is confirmed now, even during suppression: the
        // picker's own session may still be open when the space arrives.
        // The event then continues to its normal handling below.
        if case .spaceActivated(let spaceID, _) = event,
           let focus = syncState.getFocus(), focus.hasPendingFocus(forSpace: spaceID) {
            await focus.confirmPendingFocus(spaceID: spaceID)
        }

        // Lock, unlock and wake must always be processed. Dropping one during
        // an action would leave the lock flag stuck and defer every later
        // wake and display refresh until the next unlock.
        switch event {
        case .systemWoke:
            await handleSystemWake()
            return
        case .screenLocked:
            wakeDeferral.lock()
            await stateValidator?.pause()
            return
        case .screenUnlocked:
            if wakeDeferral.unlock() {
                // Runs the wake reconcile held back while locked; it resumes
                // the validator itself.
                await handleSystemWake()
            } else {
                await stateValidator?.resume()
            }
            return
        default:
            break
        }

        // Queue (don't drop) window create/destroy that arrive during suppression
        // (DW-1.6, #12). They are replayed in arrival order when depth returns to 0.
        // Other events (move/resize/minimize/etc.) are still skipped — the active
        // action owns those and a fresh sweep reconciles them afterward.
        if suppressReconciliation {
            switch event {
            case .windowCreated(let windowID, _):
                suppressedEvents.enqueue(.windowCreated(wid: windowID), generation: generation)
                jlog("reconcile.suppressed.queue", data: [
                    "event": "windowCreated", "wid": Int(windowID), "gen": Int(generation),
                ])
            case .windowDestroyed(let windowID):
                suppressedEvents.enqueue(.windowDestroyed(wid: windowID), generation: generation)
                jlog("reconcile.suppressed.queue", data: [
                    "event": "windowDestroyed", "wid": Int(windowID), "gen": Int(generation),
                ])
            default:
                break
            }
            return
        }

        switch event {
        case .windowDestroyed(let windowID):
            await handleWindowDestroyed(windowID)

        case .windowCreated(let windowID, let pid):
            await handleWindowCreated(windowID, pid)

        case .systemWillSleep:
            await stateValidator?.pause()

        case .spaceActivated(let spaceID, let displayUUID):
            await handleSpaceActivated(spaceID: spaceID, displayUUID: displayUUID)

        case .displayGeometryChanged(let displayUUID):
            await handleDisplayGeometryChanged(displayUUID)

        case .windowMoved(let windowID, let frame):
            await handleWindowMoved(windowID, frame)

        case .windowResized(let windowID, let frame):
            await handleWindowMoved(windowID, frame)

        case .windowMinimized(let windowID):
            await handleWindowMinimized(windowID)

        case .windowDeminimized(let windowID):
            await handleWindowDeminimized(windowID)

        case .displayConnected(let displayUUID):
            await handleDisplayConnected(displayUUID)

        case .displayDisconnected(let displayUUID):
            await handleDisplayDisconnected(displayUUID)

        case .appTerminated(let app):
            await handleAppTerminated(app)

        default:
            // Ignore other events (app lifecycle, title changes, etc.)
            break
        }
    }

    // MARK: - Event Handlers

    // handleAppTerminated: instrumentation-only scan over gridState cells.
    // When an app dies we want to tell, post-mortem, whether the crash was
    // correlated with cells still referencing wids owned by the dying pid.
    // Does NOT mutate state — the per-window AX destroy flow still runs.
    private func handleAppTerminated(_ app: NSRunningApplication) async {
        guard let gridState, let stateProvider else { return }
        let pid = app.processIdentifier

        // Collect the per-space assignments snapshot from GridState.
        let spaceIDs = await gridState.getSpaceIDs()
        var assignmentsBySpace: [String: [String: [UInt32]]] = [:]
        for spaceID in spaceIDs {
            assignmentsBySpace[spaceID] = await gridState.getWindowAssignments(spaceID: spaceID)
        }

        // Build space→display map from wmState.
        let wmState = await stateProvider.getState()
        var spaceToDisplay: [String: String] = [:]
        for (spaceID, space) in wmState.spaces {
            spaceToDisplay[spaceID] = space.displayUUID
        }

        let stale = AppTermReconciler.findStaleCells(
            pid: pid,
            wmState: wmState,
            assignmentsBySpace: assignmentsBySpace,
            spaceToDisplay: spaceToDisplay
        )

        let payload: [[String: Any]] = stale.map { entry in
            [
                "display": entry.display,
                "cell": entry.cell,
                "wids": entry.wids.map { Int($0) }
            ]
        }

        jlog("app.term.reconcile", data: [
            "app": app.localizedName ?? "?",
            "pid": Int(pid),
            "displays_with_stale_wids": payload
        ])
    }

    private func handleWindowDestroyed(_ windowID: UInt32) async {
        // Record destruction for any AX-querying sweep/handler currently
        // suspended so it won't repopulate bookkeeping maps upon resuming.
        destroyEventSeq &+= 1
        if axQueryDepth > 0 {
            destroyedAtSeq[windowID] = destroyEventSeq
        }

        // Drop per-window sweep bookkeeping so these maps cannot grow without
        // bound across a long-lived server with heavy window churn.
        subroleRequeryAttempts.removeValue(forKey: windowID)
        axAbsentStreak.removeValue(forKey: windowID)
        axAbsentRetryAt.removeValue(forKey: windowID)
        lastAXAbsentSkipped.remove(windowID)
        notStandardGrace.removeValue(forKey: windowID)
        notStandardExpired.remove(windowID)
        FloatOverrides.remove(windowID)

        // Remove window from GridState (all spaces)
        await gridState?.removeWindowFromAllSpaces(windowID)

        // Tell border renderer to clean up borders for this window
        await borderRenderer?.handleWindowDestroyed(windowID: windowID)

        // Sync borders for current space (assignments changed)
        await syncBordersForCurrentSpace()

        jlog("reconcile.win.destroy", data: ["wid": windowID])
    }

    // pid is the creating process id when known from the live event. It is
    // currently informational only — the handler resolves everything it needs
    // from windowState — so suppressed-event replay may pass nil.
    private func handleWindowCreated(_ windowID: UInt32, _ pid: pid_t?) async {
        guard let stateProvider else {
            jlog("reconcile.win.create.bail", data: ["wid": windowID, "reason": "no_stateProvider"])
            return
        }
        let wmState = await stateProvider.getState()

        guard let gridState else {
            jlog("reconcile.win.create.bail", data: ["wid": windowID, "reason": "no_gridState"])
            return
        }

        // Get the window state from StateManager
        guard let windowState = wmState.windows[String(windowID)] else {
            jlog("reconcile.win.create.bail", data: [
                "wid": windowID,
                "reason": "not_in_state",
                "windowCount": wmState.windows.count
            ])
            return
        }

        // Resolve the space from the window's actual OS-level space assignment.
        // With multiple monitors the focused space can differ from the window's
        // display, so metadata.activeSpaceID is unreliable here.
        guard let spaceID = await resolveWindowSpace(windowState, gridState: gridState, wmState: wmState) else {
            jlog("reconcile.win.create.bail", data: ["wid": windowID, "reason": "no_spaceID"])
            return
        }

        let layoutID = await gridState.getCurrentLayout(spaceID: spaceID)
        if layoutID.isEmpty {
            jlog("reconcile.win.create.bail", data: ["wid": windowID, "reason": "no_layout", "space": spaceID])
            return
        }

        // Check if window is tileable
        guard isTileable(window: windowState) else {
            await gridState.rejectWindow(windowID)
            jlog("reconcile.win.create.bail", data: [
                "wid": windowID,
                "reason": "not_tileable",
                "role": windowState.role ?? "nil",
                "subrole": windowState.subrole ?? "nil",
                "w": windowState.frame.width,
                "h": windowState.frame.height
            ])
            return
        }

        // Check window classification
        let appName = windowState.appName ?? ""
        let category = classifyWindow(window: windowState, appName: appName)
        if category != .standard {
            // #41: track for grace re-evaluation rather than a terminal bail.
            // A window whose buttons populate slightly after creation reads as
            // floating here; the grace sweep re-classifies it shortly after.
            if notStandardGrace[windowID] == nil {
                notStandardGrace[windowID] = CFAbsoluteTimeGetCurrent()
            }
            jlog("reconcile.win.create.bail", data: [
                "wid": windowID,
                "reason": "not_standard",
                "category": String(describing: category),
                "grace": true,
                "app": appName
            ])
            return
        }
        // Window classified standard — clear any prior not_standard grace entry.
        notStandardGrace[windowID] = nil

        // Skip if window is already assigned (e.g., via pending launch target from poll)
        let assignments = await gridState.getWindowAssignments(spaceID: spaceID)
        for (_, windowIDs) in assignments {
            if windowIDs.contains(windowID) {
                jlog("reconcile.win.create.skip", data: ["wid": windowID, "reason": "already_assigned"])
                return
            }
        }

        // Check locked rules: if window matches a locked app rule, assign to its reserved cell.
        // Search current space first, then all spaces (the locked cell may be on another display).
        let appRules: [GridAppRule]
        if let override = _test_appRuleOverride {
            appRules = override
        } else {
            let config = gridConfig
            appRules = await MainActor.run { config?.appRules ?? [] }
        }
        let bundleID = wmState.applications[String(windowState.pid)]?.bundleIdentifier
        let lockedCell = getLockedCell(
            appName: appName,
            bundleID: bundleID,
            appRules: appRules
        )

        if let lockedCell {
            // Try current space first
            if assignments[lockedCell] != nil {
                await gridState.assignWindow(windowID, toCellID: lockedCell, inSpace: spaceID)
                try? await syncState.getApply()?.applyCellLayout(spaceID: spaceID, cellID: lockedCell)
                await syncBordersForCurrentSpace()
                jlog("reconcile.win.create.locked", data: [
                    "wid": windowID,
                    "cell": lockedCell,
                    "space": spaceID,
                    "app": appName,
                ])
                return
            }

            // Current space doesn't have the locked cell — search other spaces
            let allSpaceIDs = await gridState.getSpaceIDs()
            for otherSpaceID in allSpaceIDs where otherSpaceID != spaceID {
                let otherLayout = await gridState.getCurrentLayout(spaceID: otherSpaceID)
                guard !otherLayout.isEmpty else { continue }
                let otherAssignments = await gridState.getWindowAssignments(spaceID: otherSpaceID)
                if otherAssignments[lockedCell] != nil {
                    await gridState.assignWindow(windowID, toCellID: lockedCell, inSpace: otherSpaceID)
                    let displayUUID = findDisplayUUIDForSpace(otherSpaceID, from: wmState)
                    if let displayUUID {
                        // The locked cell's space is currently visible — position now.
                        try? await syncState.getApply()?.applyCellLayout(spaceID: otherSpaceID, cellID: lockedCell)
                        await syncBordersForSpace(otherSpaceID, displayUUID: displayUUID)
                        jlog("reconcile.win.create.locked", data: [
                            "wid": windowID,
                            "cell": lockedCell,
                            "space": otherSpaceID,
                            "crossDisplay": true,
                            "app": appName,
                        ])
                    } else {
                        // #32: the locked cell's space is NOT visible on any
                        // display. Move the window to that space so the next
                        // displacement sweep does not bounce it back into the
                        // original space, defeating the locked rule. If the move
                        // fails the assignment still stands (deferred until the
                        // space becomes active).
                        var moved = false
                        if let targetSpaceNum = UInt64(otherSpaceID) {
                            moved = syncState.getWindowController()?.moveWindowToSpace(
                                windowID: windowID, spaceID: targetSpaceNum
                            ) ?? false
                        }
                        if !moved {
                            // SLS move failed — assignment still stands (deferred)
                            // but log err.verify so the failure is observable.
                            jlog("err.verify", data: [
                                "wid": windowID,
                                "cell": lockedCell,
                                "space": otherSpaceID,
                                "reason": "moveWindowToSpace.failed",
                            ])
                        }
                        jlog("reconcile.win.create.locked", data: [
                            "wid": windowID,
                            "cell": lockedCell,
                            "space": otherSpaceID,
                            "crossDisplay": true,
                            "inactive": true,
                            "moved": moved,
                            "app": appName,
                        ])
                    }
                    return
                }
            }
        }

        // Auto-assign: prefer focused cell (if non-empty and not locked), else least-populated
        let locked = lockedCellIDs(appRules: appRules)
        let focusedCell = await gridState.getFocusedCell(spaceID: spaceID)
        let targetCell = GridReconciler.pickTargetCell(
            focusedCell: focusedCell,
            assignments: assignments,
            locked: locked
        )

        if !targetCell.isEmpty {
            await gridState.assignWindow(windowID, toCellID: targetCell, inSpace: spaceID)

            // Place it now, like every other path into a cell. Assigning alone
            // left a new window at its own size inside a full-screen cell until
            // the user re-applied the layout (ska: 44 of 135 manual applies came
            // within 30s of an adoption). Only for a showing space: display
            // bounds resolve through the display's current space, so a
            // background space would just log err.layout.zero_bounds. A window
            // adopted there is placed by the next layout apply, as before.
            // Also only when the window's own space is known: an unknown one
            // (e.g. just un-minimized) resolved to the focused space, and
            // laying it out there could pull it across displays.
            if !windowState.spaces.isEmpty,
               wmState.displays.contains(where: { String($0.currentSpaceID) == spaceID }) {
                try? await syncState.getApply()?.applyCellLayout(spaceID: spaceID, cellID: targetCell)
            }

            // Sync borders after assignment
            await syncBordersForCurrentSpace()
        }

        jlog("reconcile.win.create", data: ["wid": windowID, "cell": targetCell])
    }

    // Re-arm a pending target that was consume-before-await'd but then skipped.
    // Only restores when no newer target was armed during the await (a fresh
    // pick takes precedence over a stale re-arm).
    private func restorePendingTarget(_ target: PendingLaunchTarget) {
        syncState.restorePendingLaunchTarget(target)
    }

    private func handlePendingLaunchWindow(_ windowID: UInt32, _ pid: pid_t) async {
        // #18: consume-before-await. Snapshot the target and clear the live
        // field BEFORE the first await so two interleaved invocations (the event
        // path and the 300ms sweep) cannot both observe it non-nil and both
        // claim the same cell. Skip paths re-arm via restorePendingTarget so a
        // later real window can still claim it.
        guard let target = syncState.takePendingLaunchTarget() else {
            // No target (race condition safety) -- fall through
            await handleWindowCreated(windowID, pid)
            return
        }

        // Timeout -- target is stale; drop it and fall through (unrecoverable).
        let elapsed = CFAbsoluteTimeGetCurrent() - target.createdAt
        if elapsed > pendingLaunchTimeout {
            jlog("reconcile.pending.expired", data: ["elapsed": elapsed])
            await handleWindowCreated(windowID, pid)
            return
        }

        // Get window state from StateManager (first await — target already consumed).
        guard let stateProvider else {
            restorePendingTarget(target)
            return
        }
        let wmState = await stateProvider.getState()
        guard let windowState = wmState.windows[String(windowID)] else {
            // Window not in state yet -- re-arm and let a later event retry.
            restorePendingTarget(target)
            jlog("reconcile.pending.skip", data: ["wid": windowID, "reason": "not_in_state"])
            return
        }

        // #31: match the launched window to the picked app. A pid-less target
        // (NSWorkspace completion not yet fired) requires a bundle-id match; once
        // the PID is known it is authoritative. A foreign window may not claim a
        // pid-less target — re-arm and route it to ordinary auto-assign.
        let windowBundleID = wmState.applications[String(windowState.pid)]?.bundleIdentifier
        if !PendingLaunchPolicy.matchesTarget(
            windowBundleID: windowBundleID,
            targetBundleID: target.bundleID,
            windowPID: windowState.pid,
            targetPID: target.pid
        ) {
            restorePendingTarget(target)
            jlog("reconcile.pending.skip", data: [
                "wid": windowID,
                "reason": "no_match",
                "gotBundle": windowBundleID ?? "nil",
                "wantBundle": target.bundleID ?? "nil",
                "gotPid": pid,
                "wantPid": target.pid ?? 0,
            ])
            await handleWindowCreated(windowID, pid)
            return
        }

        // Re-arm and skip (don't consume) if window is a phantom: non-tileable.
        if !isTileable(window: windowState) {
            restorePendingTarget(target)
            jlog("reconcile.pending.skip", data: [
                "wid": windowID,
                "reason": "not_tileable",
                "w": windowState.frame.width,
                "h": windowState.frame.height,
            ])
            await handleWindowCreated(windowID, pid)
            return
        }

        // Re-arm and skip if window is modal — modal dialogs are transient and
        // should not consume the pending target.
        // Accept floating-classified windows (e.g. System Settings lacks a
        // fullscreen button) since the user explicitly chose this app via picker.
        if windowState.isModal {
            restorePendingTarget(target)
            jlog("reconcile.pending.skip", data: [
                "wid": windowID,
                "reason": "modal",
            ])
            await handleWindowCreated(windowID, pid)
            return
        }

        // Window appeared on the wrong space — try to move it to the target space.
        let actualSpaceID = windowState.spaces.first.map { String($0) }
            ?? findCurrentSpaceID(from: wmState)
        if actualSpaceID == nil || actualSpaceID != target.spaceID {
            guard let targetSpaceNum = UInt64(target.spaceID) else {
                await handleWindowCreated(windowID, pid)
                return
            }
            let moved = syncState.getWindowController()?.moveWindowToSpace(windowID: windowID, spaceID: targetSpaceNum) ?? false
            if !moved {
                jlog("reconcile.pending.space.mismatch", data: [
                    "expected": target.spaceID,
                    "actual": actualSpaceID ?? "nil",
                    "move": "failed",
                ])
                await handleWindowCreated(windowID, pid)
                return
            }
            jlog("reconcile.pending.space.moved", data: [
                "expected": target.spaceID,
                "actual": actualSpaceID ?? "nil",
                "wid": windowID,
            ])
        }

        // Target space lost its layout (unrecoverable) -- target stays consumed.
        guard let gridState else { return }
        let layoutID = await gridState.getCurrentLayout(spaceID: target.spaceID)
        if layoutID.isEmpty {
            await handleWindowCreated(windowID, pid)
            return
        }

        // All checks passed: target already consumed -- assign window to the cell.
        await gridState.prependWindow(windowID, toCellID: target.cellID, inSpace: target.spaceID)
        await gridState.setFocus(spaceID: target.spaceID, cellID: target.cellID, windowIndex: 0)

        // Apply layout to position all windows in the cell
        try? await syncState.getApply()?.applyCellLayout(spaceID: target.spaceID, cellID: target.cellID)

        // Focus the new window via accessibility
        _ = try? await syncState.getFocus()?.focusWindowByID(windowID)

        // Sync borders to reflect new assignment
        await syncBordersForCurrentSpace()

        jlog("reconcile.win.create.picker", data: ["wid": windowID, "cell": target.cellID])
    }

    private func handleFocusChanged(_ focusState: FocusState) async {
        guard let gridState, let stateProvider, let windowID = focusState.windowID else { return }

        // During suppression (bulk ops: layout apply, picker, terminal, focus),
        // skip entirely -- the caller sets GridState focus explicitly.
        if suppressReconciliation {
            jlog("reconcile.focus.suppressed", data: ["wid": windowID])
            return
        }

        // Snapshot action generation before awaiting so an action starting while
        // this handler is suspended cannot have its focus overwritten on resume.
        let genAtStart = generation

        // Check fence: if this window is fenced, drop the OS event.
        // Fences are per-window: other windows' events pass through normally.
        if isWindowFenced(windowID) {
            jlog("reconcile.focus.fenced", data: ["wid": windowID])
            return
        }

        // Cell-level fence guard: if this window is NOT directly fenced but shares a
        // cell with a fenced window, drop the event. This prevents collateral OS focus
        // events (e.g., a previously-focused co-cell window surfacing briefly) from
        // overwriting the lastFocusedWid that a move command set intentionally.
        if await isCellMateOfFencedWindow(windowID) {
            jlog("reconcile.focus.fenced.cell", data: ["wid": windowID])
            return
        }

        // Resolve spaceID and displayUUID.
        // Primary: look up the window's actual space from GridState (authoritative
        // after moves, since we update GridState synchronously).
        // Fallback: metadata.activeSpaceID (for windows not yet in GridState).
        var spaceID: String
        var displayUUID: String

        if let gridSpaceID = await gridState.findSpaceContaining(windowID: windowID) {
            // Window is tracked in GridState — use its actual space
            spaceID = gridSpaceID
            let wmState = await stateProvider.getState()
            displayUUID = findDisplayUUIDForSpace(gridSpaceID, from: wmState) ?? ""
        } else if focusState.spaceID != 0 {
            // Event carries space info (rare but handle it)
            spaceID = String(focusState.spaceID)
            displayUUID = focusState.displayUUID
        } else {
            // Window not in GridState — fall back to metadata
            let wmState = await stateProvider.getState()
            guard let resolved = findCurrentSpaceID(from: wmState) else { return }
            spaceID = resolved
            displayUUID = findCurrentDisplayUUID(from: wmState) ?? ""
        }

        // Detect space change
        let spaceChanged = focusState.previousSpaceID != nil
            && focusState.previousSpaceID != focusState.spaceID
            && focusState.spaceID != 0

        if spaceChanged {
            await handleSpaceChanged(
                newSpaceID: spaceID,
                displayUUID: displayUUID
            )
        }

        // Update GridState focus to match OS focus
        let cellID = await gridState.getWindowCell(windowID: windowID, inSpace: spaceID)
        let cellWindows: [UInt32]
        if let cellID {
            cellWindows = await gridState.getCellWindows(spaceID: spaceID, cellID: cellID)
        } else {
            cellWindows = []
        }

        // Re-check suppression, action generation, and window fence after awaits
        // so a stale pre-action focus event cannot clobber an action's focus.
        let stillFenced = isWindowFenced(windowID)
        let stillCellMateFenced = stillFenced ? false : await isCellMateOfFencedWindow(windowID)
        guard !suppressReconciliation,
              generation == genAtStart,
              !stillFenced,
              !stillCellMateFenced else {
            jlog("reconcile.focus.suppressed", data: ["wid": windowID, "postAwait": true])
            return
        }

        if let cellID {
            let windowIndex = cellWindows.firstIndex(of: windowID) ?? 0
            await gridState.setFocus(spaceID: spaceID, cellID: cellID, windowIndex: windowIndex)
        }

        // Update border focus and sync
        if !displayUUID.isEmpty {
            await borderRenderer?.updateFocus(
                newFocusedWindow: windowID,
                displayUUID: displayUUID
            )
            await syncBordersForSpace(spaceID, displayUUID: displayUUID)
        }
    }

    private func handleSpaceChanged(newSpaceID: String, displayUUID: String) async {
        // When user switches spaces, the new space may or may not have a layout
        guard let gridState else { return }

        let layoutID = await gridState.getCurrentLayout(spaceID: newSpaceID)
        if !layoutID.isEmpty {
            // Space has a layout -- sync borders for it
            await syncBordersForSpace(newSpaceID, displayUUID: displayUUID)
        }
        // No layout on this space -- borders will be empty
        // (SimpleBorderManager handles this via empty assignments on next sync)

        jlog("reconcile.space.change", data: ["space": newSpaceID, "display": displayUUID])
    }

    // macOS reassigned a space ID on a display (fullscreen app create/destroy).
    // Migrate GridState from the old ID to the new one so window assignments
    // survive, and reset AX orphan counts so the validator doesn't prune
    // windows that are only transiently invisible during the shuffle.
    private func handleSpaceIDReassigned(
        oldSpaceID: String,
        newSpaceID: String,
        displayUUID: String
    ) async {
        guard let gridState else { return }

        let migratedWids = await gridState.migrateSpace(from: oldSpaceID, to: newSpaceID)

        if !migratedWids.isEmpty {
            // Reset orphan tracking — these windows are real, just briefly
            // invisible to AX during the space ID transition.
            await stateValidator?.resetOrphanCounts(for: migratedWids)

            // Sync borders for the new space ID so they don't go blank.
            await syncBordersForSpace(newSpaceID, displayUUID: displayUUID)

            jlog("reconcile.space.reassign", data: [
                "old": oldSpaceID,
                "new": newSpaceID,
                "display": displayUUID,
                "migratedWindows": migratedWids.count,
            ])
        } else {
            jlog("reconcile.space.reassign.noop", data: [
                "old": oldSpaceID,
                "new": newSpaceID,
                "display": displayUUID,
            ])
        }
    }

    // Plain desktop switch (#2/#20): the space already exists, nothing to
    // migrate. Resync borders for the newly-active space so the highlight
    // follows the switch instead of going stale. Replaces the dead
    // FocusState.previous*-gated handleSpaceChanged border path.
    private func handleSpaceActivated(spaceID: String, displayUUID: String) async {
        guard !displayUUID.isEmpty else {
            jlog("reconcile.space.activated.no_display", data: ["space": spaceID])
            return
        }

        // Reset AX orphan tracking on a plain desktop switch, for the same
        // reason handleSpaceIDReassigned does it: windows on the space we just
        // left stop appearing in their app's AX window list, which the
        // validator's 2-cycle threshold reads as death rather than as a
        // transition.
        //
        // Measured over 57.8h of logs: intervals within +/-120s of a space or
        // active-display change cover only ~6.5% of the timeline but contain
        // 93% of all ax_orphan prunes (14x lift). Those prunes were false
        // positives — the pruned window was re-adopted moments later, which is
        // the prune/re-adopt churn observed on Spotify, WhatsApp, Activity
        // Monitor and Chrome. Clearing the counts here makes the validator
        // re-observe a window for 2 fresh cycles after a switch before
        // concluding anything.
        await stateValidator?.resetAllOrphanCounts()

        await syncBordersForSpace(spaceID, displayUUID: displayUUID)
        syncState.getGeometryNotifier()?.notifyGeometryChanged(reason: "space.activated", spaceID: spaceID)
        jlog("reconcile.space.activated", data: ["space": spaceID, "display": displayUUID])
        scheduleMembershipSweep()
    }

    // Debounced adopt + displaced sweep after a window move or space switch.
    // Both sweeps used to run only at the end of a hotkey action, so a window
    // dragged to another display stayed in its old cell (ska: 10 min; Mac
    // Studio: 58 h), and windows back from behind a fullscreen app stayed out
    // of the grid until the next hotkey (9 h). The delay covers the ~3s lag of
    // StateManager's cached space list.
    private var membershipSweepTask: Task<Void, Never>?
    private let membershipSweepDelay: Duration = .milliseconds(3500)

    private func scheduleMembershipSweep(dragDeferrals: Int = 0) {
        let task = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.membershipSweepDelay)
            guard !Task.isCancelled, !self.suppressReconciliation else { return }
            // Mid-drag: wait for the drop rather than snapping the window into
            // a cell under the cursor. Capped (~35s) so a latched button can't
            // turn the sweeps off.
            if NSEvent.pressedMouseButtons != 0 && dragDeferrals < 10 {
                await self.scheduleMembershipSweep(dragDeferrals: dragDeferrals + 1)
                return
            }
            await self.adoptUntrackedTileables()
            // Adoption awaits; an action may have begun meanwhile, and the
            // displaced sweep could bounce a hotkey move back before its grace
            // is set.
            guard !Task.isCancelled, !self.suppressReconciliation else { return }
            await self.sweepDisplacedWindows()
        }
        let previous = membershipSweepTask
        membershipSweepTask = task
        previous?.cancel()
    }

    // Config file saved and reloaded. Re-check untracked windows now, so a new
    // appRules `tile: true` takes effect a few seconds after saving instead of
    // waiting for the next hotkey or window move.
    nonisolated func handleConfigReload() {
        syncState.getGeometryNotifier()?.notifyGeometryChanged(reason: "config.reload")
        Task {
            await self.scheduleMembershipSweep()
        }
    }

    // Debounce window for geometry-only display reconfiguration (#25). Multiple
    // didChangeScreenParameters notifications fire in a burst during a
    // resolution change or Dock animation; coalesce them into one reapply.
    private var geometryReapplyTask: Task<Void, Never>?

    // #25: resolution/scaling/Dock geometry changed for a display with the same
    // UUID. Reapply layouts (debounced) so windows resize to the new bounds.
    private func handleDisplayGeometryChanged(_ displayUUID: String) async {
        jlog("reconcile.dsp.geometry", data: ["display": displayUUID])

        // Locked: the unlock reconcile refreshes every display instead.
        if !wakeDeferral.wake() {
            jlog("reconcile.dsp.geometry.deferred", data: ["display": displayUUID])
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(300))
            if Task.isCancelled { return }
            let errors = await self.syncState.getApply()?.refreshAllDisplays(displayFilter: displayUUID) ?? []
            if !errors.isEmpty {
                jlog("warn.reconcile.dsp.geometry.errors",
                     data: ["display": displayUUID, "errorCount": errors.count])
            }
            self.syncState.getGeometryNotifier()?.notifyGeometryChanged(reason: "display.geometry")
        }
        let previous = geometryReapplyTask
        geometryReapplyTask = task
        previous?.cancel()
    }

    private func handleSystemWake() async {
        guard let stateProvider, let gridState else { return }

        // Locked: hold the whole reconcile (migrate, validate, refresh) until
        // unlock. Refreshing from the login screen's window list is what
        // emptied every cell.
        if !wakeDeferral.wake() {
            jlog("reconcile.wake.deferred")
            return
        }

        jlog("reconcile.wake.start")

        // Capture wmState once for consistency across all steps
        let wmState = await stateProvider.getState()

        // Store the validation work as a tracked task so commands can await completion
        // via awaitWakeCompletion(). The task reference is cleared on completion.
        let task = Task { [weak self] in
            guard let self else { return }

            // Step 0: Resume the validator. A wake that arrives while locked
            // is deferred above and replayed on unlock (DW-2.5, #23).
            await self.stateValidator?.resume()

            // Step 1: Migrate space IDs (macOS may reassign after sleep)
            let migrated = await gridState.migrateSpaceIDs(
                currentDisplaySpaces: GridReconciler.displaySpaceMap(wmState)
            )
            if migrated {
                jlog("reconcile.wake.migrated")
            }

            // Step 1.5: Reset AX orphan counts before validate runs so
            // pre-sleep stale counts cannot push real windows past the
            // 2-cycle prune threshold during the wake stabilization window.
            await self.stateValidator?.resetAllOrphanCounts()

            // Step 2: Full state validation after migration.
            // Re-fetch wmState so validator sees correct space IDs post-migration.
            let freshWmState = await stateProvider.getState()
            await self.stateValidator?.validate(wmState: freshWmState)

            // Step 2.5: Reapply layouts on every active space. Display
            // reconnect already does this (handleDisplayConnected); wake
            // must too, otherwise windows do not snap back into cells
            // after sleep. refreshAllDisplays does not throw — failures
            // are returned as a per-display error array.
            jlog("reconcile.wake.refresh.start")
            let refreshErrors = await self.syncState.getApply()?.refreshAllDisplays() ?? []
            if !refreshErrors.isEmpty {
                jlog("warn.reconcile.wake.refresh.errors",
                     data: ["errorCount": refreshErrors.count])
            }

            // Step 3: Sync borders for current space
            await self.syncBordersForCurrentSpace()

            jlog("reconcile.wake.done")
        }
        syncState.setWakeValidationTask(task)

        // Await the task so handleSystemWake() itself doesn't return until
        // everything is done. This preserves the existing guarantee that wake
        // handling is synchronous from the event handler's perspective.
        await task.value

        // Clear the task reference so subsequent commands pass through
        // immediately. Done here rather than inside the task, which could
        // finish before the assignment above and race it.
        syncState.setWakeValidationTask(nil)
    }

    private func handleWindowMoved(_ windowID: UInt32, _ frame: CGRect) async {
        await borderRenderer?.handleWindowMoved(windowID: windowID, newFrame: frame)
        scheduleMembershipSweep()

        // Re-evaluate rejected windows that may now be tileable (e.g. Ghostty
        // emits a 0x0 AX window at creation, then resizes to real dimensions).
        guard let gridState, await gridState.isWindowRejected(windowID) else { return }
        let nowTileable = frame.width >= 100 && frame.height >= 100
        guard nowTileable else { return }

        guard let stateProvider else { return }
        let wmState = await stateProvider.getState()
        guard let windowState = wmState.windows[String(windowID)] else { return }

        // Full isTileable check before unrejecting — prevents reject-unreject
        // loops for windows with valid dimensions but non-standard subrole
        // (e.g. Chrome AXUnknown dropdowns).
        guard isTileable(window: windowState) else { return }

        // Third admission door -- gate it on the same live oracle.
        let destroySeqAtStart = destroyEventSeq
        axQueryDepth += 1
        defer {
            axQueryDepth -= 1
            if axQueryDepth == 0 { destroyedAtSeq.removeAll() }
        }

        guard let axWindowIDs = await queryAXWindowIDs(pid: windowState.pid),
              axWindowIDs.contains(windowID) else {
            jlog("reconcile.unreject.skip", data: ["wid": Int(windowID), "reason": "ax_absent"])
            return
        }

        // Re-check after AX IPC suspension: the window may have been destroyed,
        // already unrejected, or changed while we were suspended.
        guard !suppressReconciliation,
              !wasDestroyedSince(destroySeqAtStart, windowID: windowID),
              await gridState.isWindowRejected(windowID) else { return }
        let freshWMState = await stateProvider.getState()
        guard let freshWindow = freshWMState.windows[String(windowID)],
              freshWindow.pid == windowState.pid,
              isTileable(window: freshWindow),
              !wasDestroyedSince(destroySeqAtStart, windowID: windowID) else { return }

        axAbsentStreak.removeValue(forKey: windowID)
        axAbsentRetryAt.removeValue(forKey: windowID)
        lastAXAbsentSkipped.remove(windowID)
        await gridState.unrejectWindow(windowID)
        jlog("reconcile.win.unrejected", data: ["wid": windowID, "w": frame.width, "h": frame.height])

        if syncState.hasPendingLaunchTarget() {
            await handlePendingLaunchWindow(windowID, freshWindow.pid)
        } else {
            await handleWindowCreated(windowID, freshWindow.pid)
        }
    }

    private func handleWindowMinimized(_ windowID: UInt32) async {
        // Minimized window should be removed from cell assignment.
        guard let gridState else { return }

        // #30: resolve the window's TRACKED space, not the focused display's
        // active space. A window minimized on another display/space (or via
        // CLI) was previously removed from the wrong space (a silent no-op),
        // leaving its cell slot reserved forever. Fall back to all-spaces.
        if let trackedSpaceID = await gridState.findSpaceContaining(windowID: windowID) {
            await gridState.removeWindow(windowID, fromSpace: trackedSpaceID)
        } else {
            // Minimizing is not a death either -- the wid stays valid and the
            // window comes back. Keep any rejection, same rule as ax_orphan.
            await gridState.removeWindowFromAllSpaces(windowID, forgetRejection: false)
        }
        await syncBordersForCurrentSpace()

        jlog("reconcile.win.min", data: ["wid": windowID])
    }

    private func handleWindowDeminimized(_ windowID: UInt32) async {
        // Treat like a new window creation for tiling purposes
        guard let stateProvider else { return }
        let wmState = await stateProvider.getState()
        guard let windowState = wmState.windows[String(windowID)] else { return }

        let pid = windowState.pid
        await handleWindowCreated(windowID, pid)

        jlog("reconcile.win.unmin", data: ["wid": windowID])
    }

    // Per-display space IDs from wmState, numerically sorted for positional
    // pairing (#6: [String].sorted() is lexicographic, pairing "999" ahead of
    // "1001").
    static func displaySpaceMap(_ wmState: WindowManagerState, displayFilter: String? = nil) -> [String: [String]] {
        var map: [String: [String]] = [:]
        for display in wmState.displays where displayFilter == nil || display.uuid == displayFilter {
            let spaceIDs = wmState.spaces.compactMap { key, space in
                space.displayUUID == display.uuid ? key : nil
            }
            map[display.uuid] = SpaceMigrationPolicy.numericallySorted(spaceIDs)
        }
        return map
    }

    // Migrate saved space IDs to the current ones and record the current
    // per-display lists (the "old" side of the next migration). Runs at
    // startup, on display connect and on wake. It used to run only on wake,
    // so the list was often empty and the next wake or re-dock had nothing to
    // pair: vana logged old:0 and its external layouts were pruned.
    func migrateSpaceIDs(displayFilter: String? = nil) async {
        guard let gridState, let stateProvider else { return }
        let wmState = await stateProvider.getState()
        let migrated = await gridState.migrateSpaceIDs(
            currentDisplaySpaces: GridReconciler.displaySpaceMap(wmState, displayFilter: displayFilter)
        )
        if migrated {
            jlog("reconcile.spaces.migrated", data: ["display": displayFilter ?? "all"])
        }
    }

    // handleDisplayConnected
    //
    // Triggered when a display is reconnected (e.g., external monitor plugged back in).
    // GridState retains the layout and window assignments from before disconnect.
    // Re-syncs borders and reapplies layouts for the reconnected display.
    private func handleDisplayConnected(_ displayUUID: String) async {
        jlog("reconcile.display.connect", data: ["display": displayUUID])

        // Locked: the unlock reconcile refreshes every display, after space-ID
        // migration, instead of this refresh running ahead of it.
        if !wakeDeferral.wake() {
            jlog("reconcile.display.connect.deferred", data: ["display": displayUUID])
            return
        }

        // Short delay allows macOS to stabilize space/window state after reconnect
        // before we query it. Without this, wmState may not yet reflect new spaces.
        // 500ms is enough for display negotiation; short enough to feel instant.
        try? await Task.sleep(for: .milliseconds(500))

        // Pair this display's old space IDs with its new ones first. Without
        // a wake nothing else ran the migration, so a re-docked display's
        // spaces came up on the default layout.
        await migrateSpaceIDs(displayFilter: displayUUID)

        // Reapply layouts and sync borders for the reconnected display.
        // refreshAllDisplays handles: find active space, check layout,
        // reapply window positions, sync borders.
        let errors = await syncState.getApply()?.refreshAllDisplays(displayFilter: displayUUID) ?? []

        if !errors.isEmpty {
            jlog("warn.reconcile.display.connect.errors",
                 data: ["display": displayUUID, "errorCount": errors.count])
        }
        syncState.getGeometryNotifier()?.notifyGeometryChanged(reason: "display.connected")
    }

    // handleDisplayDisconnected
    //
    // Enhanced disconnect handler. Previous behavior only cleaned up borders.
    // New behavior also prunes GridState window assignments for spaces on the
    // disconnected display, preventing zombies from accumulating.
    //
    // Why windows but not spaces: macOS may keep space IDs alive for disconnected
    // displays. pruneDeadSpaces() (StateValidator) handles space cleanup when the
    // IDs are actually gone. Removing windows eagerly prevents zombie assignments
    // in cells while preserving layout config for reconnect.
    private func handleDisplayDisconnected(_ displayUUID: String) async {
        jlog("reconcile.display.disconnect", data: ["display": displayUUID])
        defer {
            syncState.getGeometryNotifier()?.notifyGeometryChanged(reason: "display.disconnected")
        }

        // Existing: clean up border state for this display
        await borderRenderer?.handleDisplayDisconnected(displayUUID: displayUUID)

        // New: prune GridState window assignments for spaces on this display
        guard let gridState, let stateProvider else { return }
        let wmState = await stateProvider.getState()

        // #52: union the post-refresh wmState spaces (may be empty — the display
        // is already gone from SLS) with GridState's OWN per-display snapshot,
        // which still remembers the disconnected display's spaces. The old
        // wmState-only lookup was dead code on a real disconnect.
        var affectedSpaceIDs = Set(wmState.spaces.compactMap { (spaceID, space) -> String? in
            space.displayUUID == displayUUID ? spaceID : nil
        })
        affectedSpaceIDs.formUnion(await gridState.getSpaceIDsForDisplay(displayUUID))

        if affectedSpaceIDs.isEmpty {
            jlog("reconcile.display.disconnect.no_spaces", data: ["display": displayUUID])
            return
        }

        // For each affected space, remove all window assignments.
        // Windows will reappear via windowCreated events when the display reconnects
        // and the user's apps are still running.
        for spaceID in affectedSpaceIDs {
            let assignments = await gridState.getWindowAssignments(spaceID: spaceID)
            for (_, windowIDs) in assignments {
                for windowID in windowIDs {
                    await gridState.removeWindow(windowID, fromSpace: spaceID)
                    jlog("reconcile.display.disconnect.prune",
                         data: ["wid": Int(windowID), "space": spaceID, "display": displayUUID])
                }
            }
        }
    }

    // MARK: - Border Sync

    private func syncBordersForCurrentSpace(source: String = "reconcile") async {
        // Get current space and display from StateManager
        guard let stateProvider else { return }

        let wmState = await stateProvider.getState()
        guard let spaceID = findCurrentSpaceID(from: wmState),
              let displayUUID = findCurrentDisplayUUID(from: wmState) else {
            return
        }

        await syncBordersForSpace(spaceID, displayUUID: displayUUID, source: source)
    }

    // Compute the live wids known to StateManager for a display — used as the
    // `live_wids` payload on bdr.empty so post-mortem can tell what windows
    // the state machine believed existed when an empty assignment was sent.
    private func computeLiveWids(displayUUID: String, wmState: WindowManagerState) -> [UInt32] {
        var wids: [UInt32] = []
        for (_, win) in wmState.windows {
            if win.displayUUID == displayUUID {
                wids.append(win.id)
            }
        }
        return wids
    }

    func syncBordersForSpace(_ spaceID: String, displayUUID: String, source: String = "reconcile") async {
        guard let gridState, let gridConfig else { return }

        // Get layout for this space
        let layoutID = await gridState.getCurrentLayout(spaceID: spaceID)
        guard !layoutID.isEmpty else {
            // No layout -- clear borders by sending empty assignments
            let liveWids: [UInt32]
            if let stateProvider {
                let wmState = await stateProvider.getState()
                liveWids = computeLiveWids(displayUUID: displayUUID, wmState: wmState)
            } else {
                liveWids = []
            }
            await borderRenderer?.setCellAssignments(
                [:],
                forDisplay: displayUUID,
                focusedWindowID: nil,
                cellStackModes: [:],
                windowOrder: nil,
                displayFrame: nil,
                source: "no_layout:\(source)",
                liveWids: liveWids
            )
            return
        }

        // Get layout definition (GridConfig is @MainActor)
        let layoutDef: GridLayoutDef
        do {
            layoutDef = try await MainActor.run { try gridConfig.getLayout(id: layoutID) }
        } catch {
            return
        }

        // Get display bounds for layout calculation
        guard let stateProvider else { return }
        let wmState = await stateProvider.getState()
        guard let bounds = findDisplayBounds(displayUUID: displayUUID, from: wmState) else {
            return
        }

        // Calculate cell bounds
        let columnRatios = await gridState.getColumnRatios(spaceID: spaceID)
        let rowRatios = await gridState.getRowRatios(spaceID: spaceID)
        let baseSpacing = await MainActor.run { gridConfig.getBaseSpacing() }
        // Calculate layout to validate it exists; cell bounds used by border manager
        _ = GridLayout.calculateLayoutWithRatios(
            layout: layoutDef,
            screenRect: bounds,
            gap: baseSpacing,
            columnRatios: columnRatios,
            rowRatios: rowRatios
        )

        // Build window-to-cell assignments map
        let spaceAssignments = await gridState.getWindowAssignments(spaceID: spaceID)
        var windowToCellMap: [UInt32: String] = [:]
        var cellStackModes: [String: String] = [:]
        var windowOrder: [String: [UInt32]] = [:]

        for (cellID, windowIDs) in spaceAssignments {
            for wid in windowIDs {
                windowToCellMap[wid] = cellID
            }
            windowOrder[cellID] = windowIDs

            // Get stack mode for cell
            let mode = await gridState.getCellStackMode(spaceID: spaceID, cellID: cellID)
            cellStackModes[cellID] = mode?.rawValue ?? "tabs"
        }

        // Get focused window
        let focusedWID = await gridState.getFocusedWindow(spaceID: spaceID)

        // Send to border renderer. The async protocol replaces the old
        // withCheckedContinuation + completion callback pattern -- the
        // conformance bridges DispatchQueue.main internally.
        let liveWids = computeLiveWids(displayUUID: displayUUID, wmState: wmState)
        await borderRenderer?.setCellAssignments(
            windowToCellMap,
            forDisplay: displayUUID,
            focusedWindowID: focusedWID != 0 ? focusedWID : nil,
            cellStackModes: cellStackModes,
            windowOrder: windowOrder,
            displayFrame: bounds,
            source: source,
            liveWids: liveWids
        )
    }

    // MARK: - Helpers

    private func findCurrentSpaceID(from wmState: WindowManagerState) -> String? {
        // Use metadata.activeSpaceID which tracks the focused display's space
        // (with multiple monitors, each display has its own active space)
        if let activeSpaceID = wmState.metadata.activeSpaceID {
            return String(activeSpaceID)
        }
        for (spaceKey, space) in wmState.spaces {
            if space.isActive {
                return spaceKey
            }
        }
        return nil
    }

    private func findCurrentDisplayUUID(from wmState: WindowManagerState) -> String? {
        // Use metadata.activeDisplayUUID which tracks the focused display
        if let activeDisplayUUID = wmState.metadata.activeDisplayUUID {
            return activeDisplayUUID
        }
        for (_, space) in wmState.spaces {
            if space.isActive {
                return space.displayUUID
            }
        }
        return nil
    }

    // Determine which tracked space a window belongs to using its OS-level
    // space list. Picks the first space that has an active layout in GridState.
    // Falls back to the focused space only when the window's spaces are unknown
    // (window just created, spaces not yet populated). A window on a known
    // space with no layout belongs to no grid: borrowing the focused space put
    // another display's windows into its cells, and now that adoption lays the
    // cell out, that would pull them across displays.
    private func resolveWindowSpace(
        _ windowState: WindowState,
        gridState: GridState,
        wmState: WindowManagerState
    ) async -> String? {
        for osSpace in windowState.spaces {
            let sid = String(osSpace)
            let layout = await gridState.getCurrentLayout(spaceID: sid)
            if !layout.isEmpty {
                return sid
            }
        }
        return windowState.spaces.isEmpty ? findCurrentSpaceID(from: wmState) : nil
    }

    private func findDisplayUUIDForSpace(_ spaceID: String, from wmState: WindowManagerState) -> String? {
        for display in wmState.displays {
            if String(display.currentSpaceID) == spaceID {
                return display.uuid
            }
        }
        return nil
    }

    private func findDisplayBounds(displayUUID: String, from wmState: WindowManagerState) -> CGRect? {
        for display in wmState.displays {
            if display.uuid == displayUUID {
                return display.visibleFrame ?? display.frame
            }
        }
        return nil
    }

    // resolveDisplacedTarget: pure decision predicate for sweepDisplacedWindows.
    //
    // Given the space GridState believes the window is on (trackedSpaceID),
    // the actual OS-reported spaces for that window (actualSpaces), and the
    // set of space IDs currently tracked in GridState (knownSpaceIDs):
    //
    //   - Returns nil  → no migration (window still on tracked space, or skip
    //                     due to ambiguity / untracked target)
    //   - Returns spaceID → migrate to that space (exactly one unambiguous match)
    //
    // Extracted as a static pure helper so tests can verify all four decision
    // branches without driving the full reconciler/actor stack.
    static func resolveDisplacedTarget(
        trackedSpaceID: String,
        actualSpaces: [UInt64],
        knownSpaceIDs: Set<String>
    ) -> String? {
        // Empty actualSpaces: minimized or off-screen — skip
        guard !actualSpaces.isEmpty else { return nil }

        // Window still on its tracked space — no displacement
        if let trackedUInt64 = UInt64(trackedSpaceID), actualSpaces.contains(trackedUInt64) {
            return nil
        }

        // Find candidate target spaces: actual spaces that GridState tracks
        let candidates = actualSpaces.filter { knownSpaceIDs.contains(String($0)) }

        // Ambiguous (multiple tracked candidates) or untracked target — skip
        guard candidates.count == 1 else { return nil }

        return String(candidates[0])
    }

    // pickTargetCell: choose the auto-assign destination cell for a new window.
    //
    // Prefers the focused cell when it is known, present in assignments, and not
    // reserved by a locked app rule. Falls back to the least-populated cell.
    // Extracted as a static pure helper so tests can verify the decision logic
    // without driving the full reconciler stack.
    static func pickTargetCell(
        focusedCell: String?,
        assignments: [String: [UInt32]],
        locked: Set<String>
    ) -> String {
        if let focused = focusedCell,
           !focused.isEmpty,
           assignments[focused] != nil,
           !locked.contains(focused) {
            return focused
        }
        let candidates = assignments.keys.filter { !locked.contains($0) }
        return candidates.sorted().min { a, b in
            (assignments[a]?.count ?? 0) < (assignments[b]?.count ?? 0)
        } ?? ""
    }

    // sweepDisplacedWindows: detect and migrate windows whose OS-level space no longer
    // matches their GridState-tracked space. Called at every suppression-depth-0 exit
    // so windows that changed spaces while suppressed are reconciled immediately.
    //
    // Skip cases (conservative — never guess):
    //   - wmState has no entry for the window (recently destroyed / invisible)
    //   - window.spaces is empty (minimized or off-screen)
    //   - window is still on its tracked space (no displacement)
    //   - window is on multiple tracked spaces simultaneously (ambiguous)
    //   - window moved to a space not tracked by GridState (unmanaged space)
    private func sweepDisplacedWindows() async {
        guard let gridState, let stateProvider else { return }

        let wmState = await stateProvider.getState()
        let trackedSpaceIDs = Set(await gridState.getSpaceIDs())
        var affectedSpaces = Set<String>()

        // Collect (wid, sourceCell, sourceSpace, targetSpace, targetCell) tuples so
        // we can apply cell layouts after all state mutations complete.
        struct Migration {
            let wid: UInt32
            let sourceSpaceID: String
            let sourceCell: String
            let targetSpaceID: String
            let targetCell: String
        }
        var migrations: [Migration] = []

        let allWids = await gridState.getAllWindowIDs()

        // Cells reserved by app rules; keep displaced windows out of them, as
        // window creation does.
        let appRules: [GridAppRule]
        if let override = _test_appRuleOverride {
            appRules = override
        } else {
            let config = gridConfig
            appRules = await MainActor.run { config?.appRules ?? [] }
        }
        let lockedCells = lockedCellIDs(appRules: appRules)

        let sweepNow = CFAbsoluteTimeGetCurrent()

        for wid in allWids {
            // FIX 1 / DW-D2: a window deliberately moved across spaces is exempt
            // from displaced-sweep correction until its grace expires (by which
            // time the lagging SLS space query catches up). Skipping here
            // prevents the just-moved window bouncing back to its origin space.
            let movedAt = syncState.crossMoveMovedAt(wid)
            if GraceWindowPolicy.withinCrossMoveGrace(
                movedAt: movedAt,
                now: sweepNow,
                graceSeconds: crossMoveGraceSeconds
            ) {
                jlog("reconcile.lift.skip", data: [
                    "wid": Int(wid),
                    "reason": "recent_cross_move",
                ])
                continue
            }
            // Prune an expired cross-move grace entry once it no longer gates.
            if movedAt != nil {
                syncState.clearCrossMoveGrace(wid)
            }

            // Resolve the space GridState believes this window is on
            guard let trackedSpaceID = await gridState.findSpaceContaining(windowID: wid) else {
                continue
            }

            // Resolve the actual OS-level spaces for this window
            guard let actualSpaces = wmState.windows[String(wid)]?.spaces else {
                // Unknown to StateManager — skip (recently destroyed or invisible)
                continue
            }

            // Delegate displacement decision to pure static helper
            guard let targetSpaceID = GridReconciler.resolveDisplacedTarget(
                trackedSpaceID: trackedSpaceID,
                actualSpaces: actualSpaces,
                knownSpaceIDs: trackedSpaceIDs
            ) else {
                continue
            }

            // Record the source cell before state mutation
            let sourceCell = await gridState.getWindowCell(windowID: wid, inSpace: trackedSpaceID) ?? ""
            // Pick a cell the target layout actually has, the same way window
            // creation does. A hardcoded "left" put windows into a cell that
            // single-tabs layouts lack, so they were never placed (vana: 16h).
            let targetFocused = await gridState.getFocusedCell(spaceID: targetSpaceID)
            let targetAssignments = await gridState.getWindowAssignments(spaceID: targetSpaceID)
            var targetCell = GridReconciler.pickTargetCell(
                focusedCell: targetFocused, assignments: targetAssignments, locked: lockedCells
            )
            // Every cell reserved: still move it. Leaving it in its source cell
            // lets the next apply there drag it back across displays.
            if targetCell.isEmpty {
                targetCell = GridReconciler.pickTargetCell(
                    focusedCell: targetFocused, assignments: targetAssignments, locked: []
                )
            }
            guard !targetCell.isEmpty else {
                jlog("reconcile.lift.skip", data: ["reason": "no_cells", "wid": Int(wid), "to": targetSpaceID])
                continue
            }

            await gridState.removeWindow(wid, fromSpace: trackedSpaceID)
            await gridState.assignWindow(wid, toCellID: targetCell, inSpace: targetSpaceID)

            jlog("reconcile.lift.migrate", data: [
                "wid": Int(wid),
                "from": trackedSpaceID,
                "to": targetSpaceID,
                "cell": targetCell,
            ])

            migrations.append(Migration(
                wid: wid,
                sourceSpaceID: trackedSpaceID,
                sourceCell: sourceCell,
                targetSpaceID: targetSpaceID,
                targetCell: targetCell
            ))
            affectedSpaces.insert(trackedSpaceID)
            affectedSpaces.insert(targetSpaceID)
        }

        // Apply cell layout for both target and vacated source cells so that
        // window geometry matches the new assignments (#19).
        let apply = syncState.getApply()
        for migration in migrations {
            try? await apply?.applyCellLayout(
                spaceID: migration.targetSpaceID,
                cellID: migration.targetCell
            )
            if !migration.sourceCell.isEmpty {
                try? await apply?.applyCellLayout(
                    spaceID: migration.sourceSpaceID,
                    cellID: migration.sourceCell
                )
            }
        }

        for spaceID in affectedSpaces {
            guard let displayUUID = findDisplayUUIDForSpace(spaceID, from: wmState) else {
                // Background space — no visible borders to update
                continue
            }
            await syncBordersForSpace(spaceID, displayUUID: displayUUID)
        }
    }

    private func findCurrentSpaceIDAsync() async -> String? {
        guard let stateProvider else { return nil }
        let wmState = await stateProvider.getState()
        return findCurrentSpaceID(from: wmState)
    }

    // MARK: - Test Helpers

    // _test_pendingLaunchTarget: read the current pending launch target.
    // Used only in tests to assert target-survival (skip-not-consume) behavior.
    nonisolated func _test_pendingLaunchTarget() -> PendingLaunchTarget? {
        syncState.getPendingLaunchTarget()
    }

    // _test_setPendingLaunchTarget: arm a pending target directly (DW-4.2/4.3).
    nonisolated func _test_setPendingLaunchTarget(_ target: PendingLaunchTarget?) {
        syncState.setPendingLaunchTarget(target)
    }

    // _test_handlePendingLaunchWindow: drive the pending-launch path (DW-4.2/4.3).
    func _test_handlePendingLaunchWindow(windowID: UInt32, pid: pid_t) async {
        await handlePendingLaunchWindow(windowID, pid)
    }

    // _test_notStandardGraceCount: number of windows tracked for not_standard
    // grace re-evaluation (DW-4.6).
    var _test_notStandardGraceCount: Int { notStandardGrace.count }

    // _test_noteCrossSpaceMove: record a cross-space move at an explicit time
    // so the grace gate can be exercised deterministically (DW-D2).
    nonisolated func _test_noteCrossSpaceMove(_ windowID: UInt32, at time: CFAbsoluteTime) {
        syncState.noteCrossSpaceMove(windowID, at: time)
    }

    // _test_shouldSkipDisplacedForGrace: drive the real grace map through the
    // real predicate exactly as sweepDisplacedWindows does (DW-D2).
    nonisolated func _test_shouldSkipDisplacedForGrace(wid: UInt32, now: CFAbsoluteTime) -> Bool {
        GraceWindowPolicy.withinCrossMoveGrace(
            movedAt: syncState.crossMoveMovedAt(wid),
            now: now,
            graceSeconds: crossMoveGraceSeconds
        )
    }

    // _test_setWindowController: inject the WindowController port (DW-4.4).
    nonisolated func _test_setWindowController(_ controller: any WindowController) {
        syncState.setWindowController(controller)
    }

    // _test_notStandardGraceSweep: drive the grace re-evaluation sweep (DW-4.6).
    func _test_notStandardGraceSweep() async {
        await notStandardGraceSweep()
    }

    // _test_setAXWindowIDs: stub the live AX window lookup that gates adoption
    // and un-rejection. Passing a closure that returns nil models an app we
    // could not reach; an empty set models a live process exposing no windows
    // (the zombie case).
    func _test_setAXWindowIDs(_ lookup: @escaping @Sendable (pid_t) -> Set<UInt32>?) {
        self.axWindowIDs = lookup
    }

    // _test_rejectedWindowSweep: drive the 300ms un-rejection sweep. This is the
    // door that first admitted zombie 1130 into a cell (sweep.unrejected @
    // ts 1788835610), so its AX gate needs cover of its own.
    func _test_rejectedWindowSweep() async {
        await rejectedWindowSweep()
    }

    // _test_handleWindowMovedUnreject: drive the move-triggered re-evaluation of
    // a rejected window -- the third admission door.
    func _test_handleWindowMovedUnreject(windowID: UInt32, frame: CGRect) async {
        await handleWindowMoved(windowID, frame)
    }

    // _test_adoptUntrackedTileables: drive the depth-0 adoption scan (DW-4.8).
    func _test_adoptUntrackedTileables() async {
        await adoptUntrackedTileables()
    }

    // _test_suppressionDepth: current suppression depth, for action-token tests (DW-1.4).
    nonisolated var _test_suppressionDepth: Int { syncState.suppressionDepthValue }

    // _test_isFenced: whether windowID is currently fenced (DW-1.3).
    nonisolated func _test_isFenced(_ windowID: UInt32) -> Bool {
        isWindowFenced(windowID)
    }

    // _test_suppressedQueueCount: number of events currently queued during
    // suppression, for replay tests (DW-1.6).
    var _test_suppressedQueueCount: Int { suppressedEvents.count }

    // _test_handle: drive the public StateEventHandler entry point so a test can
    // exercise the suppressed-event queueing branch through real wiring.
    // _test_isWindowFenced: read the fence from a test.
    nonisolated func _test_isWindowFenced(_ windowID: UInt32) -> Bool {
        isWindowFenced(windowID)
    }

    func _test_handle(_ event: StateEvent) async {
        try? await handle(event, context: EventContext(source: .manual(reason: "test")))
    }

    // _test_setup: minimal wiring for tests -- sets stateProvider and gridState
    // without registering with EventRouter or starting sweep timers.
    // Optional appRules override bypasses the gridConfig lookup in handleWindowCreated.
    func _test_setup(
        stateProvider: any StateProvider,
        gridState: GridState,
        gridConfig: GridConfig? = nil,
        lockedRules: [GridAppRule]? = nil,
        borderRenderer: (any BorderRendering)? = nil
    ) {
        self.stateProvider = stateProvider
        self.gridState = gridState
        self._test_appRuleOverride = lockedRules
        if let gridConfig {
            self.gridConfig = gridConfig
        }
        if let borderRenderer {
            self.borderRenderer = borderRenderer
        }
    }

    // Test-only override for app rules. When non-nil, handleWindowCreated
    // reads from here instead of querying gridConfig on MainActor.
    var _test_appRuleOverride: [GridAppRule]?

    // _test_triggerWindowCreated: delegates to the private handleWindowCreated
    // so tests can exercise the full orchestration path with injected fakes.
    func _test_triggerWindowCreated(windowID: UInt32, pid: pid_t) async {
        await handleWindowCreated(windowID, pid)
    }

    // _test_triggerWindowDestroyed: delegates to the private handleWindowDestroyed
    // so tests can verify border port wiring.
    func _test_triggerWindowDestroyed(windowID: UInt32) async {
        await handleWindowDestroyed(windowID)
    }

    // _test_triggerFocusChanged: delegates to the private handleFocusChanged
    // so tests can verify border port wiring for focus events.
    func _test_triggerFocusChanged(windowID: UInt32, spaceID: UInt64, displayUUID: String) async {
        let focusState = FocusState(
            windowID: windowID,
            spaceID: spaceID,
            displayUUID: displayUUID,
            trigger: .windowActivated
        )
        await handleFocusChanged(focusState)
    }

    // _test_triggerSyncBorders: delegates to syncBordersForSpace
    // so tests can verify setCellAssignments port wiring.
    func _test_triggerSyncBorders(spaceID: String, displayUUID: String) async {
        await syncBordersForSpace(spaceID, displayUUID: displayUUID, source: "test")
    }

    // _test_sweepDisplacedWindows: expose the private sweep for DW-5.3 integration tests.
    func _test_sweepDisplacedWindows() async {
        await sweepDisplacedWindows()
    }

    // _test_setGridApply: inject a GridApply instance with test hooks (DW-5.3).
    nonisolated func _test_setGridApply(_ apply: GridApply) {
        syncState.setApply(apply)
    }

    // _test_axBookkeepingCounts: inspect actor-isolated AX sweep dictionaries
    // to verify windows destroyed mid-query do not leak entries back in.
    func _test_axBookkeepingCounts() -> (
        subroleAttempts: Int,
        axAbsentStreak: Int,
        axAbsentRetryAt: Int,
        lastAXAbsentSkipped: Int
    ) {
        (
            subroleRequeryAttempts.count,
            axAbsentStreak.count,
            axAbsentRetryAt.count,
            lastAXAbsentSkipped.count
        )
    }
}
