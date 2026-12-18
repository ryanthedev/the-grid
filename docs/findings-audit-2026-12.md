# theGrid — Log & Codebase Audit (2026-12-17)

**Scope:** Mac Studio server logs (`~/.local/state/thegrid/thegrid-server.json` + `.1`–`.5`, Aug 2 – Dec 17, 2026) and full source audit of `grid-server/Sources/GridServer/` and `grid-server/Sources/GridCLI/` (`grid-notify/` excluded). Compared against [`docs/findings-log-audit-2026-10.md`](findings-log-audit-2026-10.md).

**Live runtime note:** The running `grid-server` (PID 869, `v0.9.4@3e8078e`, built Nov 5) has **219m 44s CPU over 13d 23h uptime** (~1.1% continuous, 3.8% instantaneous, 160 MB RSS) and is behind `main` (`v0.9.6@dd2540d`).

---

## Executive Summary

| Sev | Area | Finding | Log Evidence & Code Anchor | Fix |
|---|---|---|---|---|
| **P0** | `GridReconciler` | **Production `SIGABRT` crash** in `rejectedWindowSweep()` from concurrent mutation of unguarded dictionaries/sets across parallel `EventRouter` delivery and 300ms sweep tasks | `2026-11-08 14:24:42` `srv.fatal` (`SIGABRT`, uptime 74.4h, `v0.9.4@3e8078e`); `atos` resolves `srv.fatal.bt` frame directly to `GridReconciler.rejectedWindowSweep() + 7224`. Unguarded state: `GridReconciler.swift:38-47, 88-176, 689-770, 986-990, 1692` | Convert `GridReconciler` to an `actor` (or guard all mutable state under one serial executor); keep sync callers via `nonisolated` + `refLock` or `async` |
| **P0** | `StateValidator` | **Unbounded timer backlog → 1,388 MB heap spike & 5h stall:** 30s timer has no overlap guard and calls blocking AX on the cooperative pool; when an app hangs, ticks pile up holding full `WindowManagerState` copies | `2026-12-01 15:02–20:09`: 84s `validate.start` gaps (306 gaps >60s in current log); `20:09–20:16`: 485 `validate.start` & 243 `srv.alive` in 1h (every 2s), `heap_mb` **85 → 1,388 MB**; `2026-12-05 12:26`: **427 MB**. `StateValidator.swift:150-157, 261-271` | Add in-flight overlap guard to `StateValidator.start()`; move `AXWindowOracle.windowIDs` off the cooperative pool onto a dedicated AX queue; fetch `wmState` inside guarded run |
| **P1** | `StateManager` | **Primary CPU churn (~220m / 14d):** 3s poll runs unbatched, unbounded `getAXProperties` on every `role == nil` window forever + 1-by-1 `SLSCopySpacesForWindows` (~225 IPCs / 3s ≈ 75 IPCs/s) synchronously on `StateManager` actor | Live PID 869: 219:44 CPU / 14d; `warn.space.derive_override`: 10,094 post-Oct-15. `StateManager.swift:1557-1568, 1722-1756, 672-722` | Batch `SLSCopySpacesForWindows` per poll; cap/backoff `role == nil` AX re-queries per PID; add overlap guard to `startPolling`; move AX off `StateManager` actor |
| **P1** | `StateManager` | **Zombie resurrection (`#60`) logged but still applied:** `applyPollResults` detects a tombstoned window in a stale `CGWindowList` snapshot, logs `warn.poll.readd`, and calls `addWindowFromPoll` anyway | `warn.poll.readd`: **4,584** post-Oct-15 (**3,602 on Dec 4** alone: Ghostty PID 53223 1,966×, Activity Monitor PID 19369 1,599×). `StateManager.swift:1618-1625` | `continue` (skip `addWindowFromPoll`) when `GraceWindowPolicy.isResurrection(...)` is true instead of resurrecting the window |
| **P1** | `ApplicationObserver` | **Wasted AX IPC on every event + unbounded 6s timeouts:** `getWindowID` queries `kAXWindowAttribute` expecting `UInt32` (always fails, 1 wasted IPC per AX event); `observe()` uses raw `AXUIElementCreateApplication` (6s default timeout) on main thread and retries all 8 notifs after `-25204` | `ax.fail` `-25204` (`register_notif`): **2,354** post-Oct-15 (~295× each of 8 notifs); `ax.observer.create.failed`: 287. `ApplicationObserver.swift:58, 64-83, 164, 295-308` | Call `_AXUIElementGetWindow` directly in `getWindowID`; use `makeAppElement(pid:)` everywhere; bail out of `register_notif` loop on first `.cannotComplete` |
| **P1** | `GridReconciler` | **300ms `.userInteractive` sweep CPU churn + blocking AX on cooperative pool:** fires 3.3 Hz 24/7 (~4M ticks / 14d), copying full `WindowManagerState` up to 2×/tick; calls blocking `AXWindowOracle.windowIDs` on cooperative pool | `rejectedWindowSweep` (`:714`), `adoptUntrackedTileables` (`:368`), `handleWindowMoved` (`:1685`), `startSweepTimer` (`:564-598`) | Offload `AXWindowOracle.windowIDs` to a dedicated queue; lower sweep QoS to `.utility` and share one `wmState` snapshot across `focusSweep` + `rejectedWindowSweep` (or skip when idle/focused unchanged) |
| **P1** | `SocketServer` | **FD close-reuse race, head-of-line blocking, unbounded read buffer:** `close(socket)` runs before async `clientSockets.remove`; `broadcast()` holds `socketQueue.sync` + `writeQueue.sync` over blocking `send()`; `buffer` has no cap; `isRunning` unguarded | `sock.connect/disconnect`: 11,579 each; `SocketServer.swift:8, 161-166, 173-195, 279-298, 302-308` | Remove fd from `clientSockets` synchronously before `close()`, verify membership under lock on write, cap read buffer (e.g. 16 MB), snapshot fds before `broadcast` with `SO_SNDTIMEO`, guard `isRunning` |
| **P2** | `FocusStealGuard` / `WindowManipulator` | **7 of 8 focus-steal recoveries failed (`fixed: false`):** `scheduleStealCheck` calls main-thread-only `NSWorkspace.shared.frontmostApplication` on a background queue instead of `appIsFrontmost(pid:)` | `focus.steal`: 8 post-Oct-15; `focus.steal.result`: **7 `fixed: false`**, 1 `fixed: true`. `WindowManipulator.swift:691-714, 727-732`; `FocusStealGuard.swift:10-25` | Use `appIsFrontmost(pid:)` on `stealCheckQueue`, verify whether `kAXFocusedWindow` misses non-AX windows, and re-raise with frontmost + `kAXMainAttribute` |
| **P2** | `Borders` / `GridReconciler` | **Redundant double border sync on every focus change & discarded layout math:** `handleFocusChanged` and `focusSweep` call `updateFocus` immediately followed by `syncBordersForSpace`; `syncBordersForSpace` computes & discards `GridLayout.calculateLayoutWithRatios` | `bdr.assignments`: 47,873; `bdr.refresh`: 32,980; `bdr.rebuild`: 17,656 (`updateFocus-*` 5,955 + `atomic-*` 10,494). `GridReconciler.swift:657-661, 1425-1429, 1924-1930`; `SimpleBorderManager.swift:147` | Drop redundant `updateFocus` before `syncBordersForSpace` (which passes `focusedWindowID` atomically); remove dead `calculateLayoutWithRatios` call |
| **P2** | `GridCLI` (`RPCClient` & `MCPServer`) | **1-byte `read()` syscall loop, partial `write()`, random-space cell screenshot:** `RPCClient.readLine` reads 1 byte/syscall; `write()` ignores partial writes/`EINTR`/missing `SO_NOSIGPIPE`; `windowIdForCell` picks an arbitrary space; `waitForTitle` polls full `dump` at 150ms | `RPCClient.swift:68-73, 96-101, 139-159`; `MCPServer.swift:180, 542, 606, 692-707` | Buffered chunked `read()` + full-write loop + `SO_NOSIGPIPE` in `RPCClient`; resolve active space in `windowIdForCell`; use lightweight window-info RPC instead of full `dump` |
| **P3** | `BFDKeyHandler` | **Hot-path overhead & timer hygiene:** every system keystroke queries `NSWorkspace.shared.frontmostApplication` and linearly scans 35 global hotkeys; `start()` does not invalidate existing `healthCheckTimer` | `bfd.dbg.health`: 183,233 (15.4% of post-Oct-15 log); `bfd.dbg.timeout`: 3 post-Oct-15. `BFDKeyHandler.swift:124-146, 314-367` | Index `globalHotkeys` by `keyCode` for O(1) miss rejection; cache frontmost app via `NSWorkspace.didActivateApplicationNotification`; invalidate `healthCheckTimer` before creating |

---

## Key Log Metrics

### Corpus & Time Range

| File | Lines | Bad JSON | Start | End |
|---|---:|---:|---|---|
| `thegrid-server.json.5` | 445,220 | 0 | 2026-08-02 21:53:05 | 2026-09-06 03:16:16 |
| `thegrid-server.json.4` | 382,725 | 0 | 2026-09-13 15:19:07 | 2026-09-30 14:29:42 |
| `thegrid-server.json.3` | 389,480 | 0 | 2026-09-30 14:30:12 | 2026-10-23 07:25:00 |
| `thegrid-server.json.2` | 377,211 | 0 | 2026-10-23 07:25:00 | 2026-11-13 08:05:53 |
| `thegrid-server.json.1` | 362,709 | 0 | 2026-11-13 08:05:53 | 2026-11-30 02:41:41 |
| `thegrid-server.json` | 289,700 | 0 | 2026-11-30 02:42:07 | 2026-12-17 20:40:46 |
| **Total (136.99 days)** | **2,247,045** | **0** | **2026-08-02 21:53:05** | **2026-12-17 20:40:46** |
| **Post-Oct-15 (63.9 days)** | **1,191,337** | **0** | **2026-10-15 00:00:00** | **2026-12-17 20:40:46** |

### Top-30 Highest-Frequency Events (Post-Oct-15 vs All-Time)

| # | Event | Post-Oct-15 | % Post | All-Time | Notes |
|---:|---|---:|---:|---:|---|
| 1 | `bfd.dbg.health` | 183,233 | 15.38% | 371,759 | 30s timer |
| 2 | `validate.start` | 183,224 | 15.38% | 371,702 | 30s timer; stalled to 84s gaps on Dec 1 |
| 3 | `validate.end` | 183,224 | 15.38% | 371,702 | Paired with `validate.start` |
| 4 | `srv.alive` | 91,611 | 7.69% | 185,835 | Every 2nd `validate` (60s nominal; 2s burst on Dec 1) |
| 5 | `bdr.assignments` | 47,873 | 4.02% | 77,249 | Border sync churn |
| 6 | `bdr.refresh` | 32,980 | 2.77% | 54,951 | Often follows `updateFocus` redundantly |
| 7 | `ev.win.resize` | 31,690 | 2.66% | 50,129 | Triggers `handleWindowMoved` + `scheduleMembershipSweep` |
| 8 | `ev.focus` | 23,623 | 1.98% | 35,739 | Raw focus events |
| 9 | `grid.state.save` | 17,790 | 1.49% | 25,933 | Debounced 500ms disk save |
| 10 | `bdr.pool.releaseAll` | 17,658 | 1.48% | 25,692 | Paired with `bdr.rebuild` |
| 11 | `bdr.rebuild` | 17,656 | 1.48% | 25,690 | `atomic-displayChange` 5,490, `updateFocus-displayChange` 4,002 |
| 12 | `bdr.retarget` | 17,447 | 1.46% | 25,984 | Pooled border retargets |
| 13 | `ev.win.create` | 14,004 | 1.18% | 26,447 | Window create events |
| 14 | `win.created` | 13,908 | 1.17% | 26,341 | StateManager window adds |
| 15 | `reconcile.win.create.bail` | 13,427 | 1.13% | 26,869 | 13,144 `not_tileable`, 159 `not_in_state`, 87 `not_standard`, 37 `no_spaceID` |
| 16 | `ax.focus` | 13,314 | 1.12% | 19,939 | Programmatic focus calls |
| 17 | `cmd.dispatch` | 13,270 | 1.11% | 18,444 | Hotkey/RPC commands |
| 18 | `cmd.submit` | 13,269 | 1.11% | 18,443 | Serial command queue |
| 19 | `cmd.exec` | 13,269 | 1.11% | 18,443 | Serial command exec |
| 20 | `action.end` | 13,248 | 1.11% | 18,445 | Paired with `action.start` |
| 21 | `action.start` | 12,944 | 1.09% | 18,127 | Reconciler action brackets |
| 22 | `win.focus` | 12,897 | 1.08% | 20,768 | StateManager applied focus |
| 23 | `ev.win.destroy` | 12,676 | 1.06% | 25,650 | Window destroy events |
| 24 | `win.destroyed` | 12,676 | 1.06% | 25,649 | StateManager window removes |
| 25 | `reconcile.win.destroy` | 12,676 | 1.06% | 25,649 | Reconciler cleanup |
| 26 | `bfd.dbg.exec` | 12,446 | 1.04% | 17,301 | Hotkey triggers |
| 27 | `bfd.internal` | 12,432 | 1.04% | 17,273 | `@` internal hotkeys |
| 28 | `warn.space.derive_override` | 10,094 | 0.85% | 15,678 | Heuristic space override (Chrome/multi-display) |
| 29 | `reconcile.focus.suppressed` | 9,476 | 0.80% | 13,449 | Focus dropped during action suppression |
| 30 | `ev.win.move` | 8,408 | 0.71% | 13,847 | Window move events |

*(Note: `sweep.unreject.skip` was #6 all-time at 58,952, but dropped to **61 post-Oct-15** and **5 in the current log** after the backoff/dedup fix.)*

### Crashes, Exits & Errors (Post-Oct-15)

- **Fatal crashes:** 1 post-Oct-15 (`2026-11-08 14:24:42`, `SIGABRT`, PID 33664, uptime 267,903s / 74.4h, `v0.9.4@3e8078e`). Symbolicated via `atos -o ~/.local/state/thegrid/GridServer.app/Contents/MacOS/grid-server -l 0x102720000`:
  `CrashReporter.writeBacktraceLine` ← `crashSignalHandler` ← `libsystem/libswiftCore` ← **`GridReconciler.rejectedWindowSweep() + 7224`** ← Swift Concurrency task.
  *(Two earlier `SIGSEGV`s on Sep 13 & Sep 20 predate the Oct 15 fixes.)*
- **Non-fatal restarts (`srv.prev_exit: unknown`):** Oct 15 (deploy), Oct 25, Nov 5 (deploy), Nov 8 20:12, Nov 14 20:41, Dec 3 21:23 (preceded by `srv.atexit` at 21:20:24).
- **Top post-Oct-15 `err.*` / `warn.*` / `fail`:**
  - `warn.space.derive_override`: 10,094
  - `warn.poll.readd`: 4,584 (3,602 on Dec 4: Ghostty 1,966, Activity Monitor 1,599; 420 on Oct 29; 390 on Dec 1)
  - `ax.fail`: 2,789 (2,354 are `-25204` on `register_notif`, 287 `register_notifs`, 89 `not_in_list`, 19 `sole_window_phantom`, 16 `windows_list`, 13 `get_focused_window`, 10 `get_window_id`)
  - `warn.focus`: 328 (`ax_raise_fail` 170, `focus_returned_false` 105, `no_ax_element` 50)
  - `ax.observer.create.failed`: 287
  - `cmd.err`: 196 (`action.err`: 87); `err.focus`: 112 (42 on wid 4212, iPhone Mirroring)
  - `warn.placement`: 96 (`ax_fail`)
  - `warn.bfd.secure_input`: 17; `input.err`: 14; `err.bdr.acquire_bounds`: 11; `err.bdr.retarget`: 10; `warn.move.sls_unverified`: 7; `warn.space.migrate.count_mismatch`: 6; `ui.err`: 4; `err.layout.zero_bounds`: 2; `bdr.fail` / `err.bdr.create`: 2; `err.window`: 1
  - `sock.err`: 0 post-Oct-15 (1 all-time on Oct 6); `msg.err`: 0 post-Oct-15 (1 all-time on Sep 20)
- **Wake / sleep / lock:** 0 `ev.sys.*`, `validate.pause/resume`, or `bfd.wake.*` events post-Oct-15 on this Mac Studio (always-awake desktop). `WorkspaceObserver.swift:74-113` correctly registers `NSWorkspace` sleep/wake and `DistributedNotificationCenter` screen lock/unlock.
- **Prune / re-adopt:** `validate.win.prune` dropped to 164 post-Oct-15 (130 `ax_orphan`, 34 `dead`), and `validate.win.untracked` to 19 post-Oct-15 — the shared `AXWindowOracle` gate eliminated the adopt/prune loop.

### `heap_mb` Trends (`srv.alive`, 185,835 all-time / 91,611 post-Oct-15)

- **All-time distribution:** min 35 MB, median 115 MB, p95 157 MB, **max 1,388 MB**.
- **Normal sessions:** flat 40–188 MB across 100–260h uptimes (no steady leak).
- **Dec 1 spike (1,388 MB):** Between `15:02:11` and `20:09:17`, `validate.start` stalled to **84s intervals** for 5 hours. At `20:09:17`, queued `StateValidator` tasks began draining every 1–2s; `heap_mb` climbed linearly from **85 MB → 1,388 MB** by `20:16:40`, then dropped back to **99 MB** by `20:30:11` once the backlog cleared.
- **Dec 5 spike (427 MB):** Plateaued at 410–427 MB (`12:23–14:18`), then dropped from 363 MB → 109 MB in one 60s interval (`14:18–14:19`).

### Comparison Against October 2026 Audit (`docs/findings-log-audit-2026-10.md`)

- **Confirmed fixed:**
  - `srv.fatal.bt` raw backtrace capture worked on the first real crash (Nov 8) and pinpointed the exact crashing function (`GridReconciler.rejectedWindowSweep`).
  - `sweep.unreject.skip` backoff/dedup cut log spam from 58,952 to 5 in the current log.
  - `AXWindowOracle` eliminated the adopt/prune ping-pong loop (`validate.win.untracked` down to 19 in 64 days).
  - `tile: true` adopted iPhone Mirroring (though wid 4212 still accounts for 42/112 `err.focus` entries).
- **Deferred Oct 2026 items that manifested in production:**
  - **Deferred `GridReconciler` races** (`axAbsentStreak`, `axAbsentRetryAt`, `subroleRequeryAttempts`, `lastAXAbsentSkipped`, `notStandardGrace`, `notStandardExpired`, `suppressedEvents`, `crossMoveGrace`, `pendingLaunchTarget`, `actionTokens`) directly produced the **Nov 8 `SIGABRT`** in `rejectedWindowSweep()`.
  - **Blocking AX on the cooperative pool** (flagged in `rejectedWindowSweep`, also present in `StateValidator.pruneAXOrphanedWindows` and `StateManager.updateWindowFromPoll`) directly produced the **Dec 1 5-hour stall and 1,388 MB heap spike**.
  - **`FocusStealGuard`** fired 8 times post-Oct-15 (was 0 in Oct), but failed to recover focus in **7 of 8 cases**.

---

## Ranked OmniFloor Run Charters

### 1. [P0] Serialize `GridReconciler` State & Offload Blocking AX Calls
```
Goal: Eliminate the production SIGABRT in GridReconciler.rejectedWindowSweep() and remove all blocking AX IPC from the Swift cooperative thread pool in GridReconciler.
Scope:
1) Convert GridReconciler (grid-server/Sources/GridServer/Grid/GridReconciler.swift) to an actor (or isolate all mutable state — axAbsentStreak, axAbsentRetryAt, subroleRequeryAttempts, lastAXAbsentSkipped, notStandardGrace, notStandardExpired, suppressionDepth, generationCounter, suppressedEvents, wakeDeferral, actionTokens, pendingLaunchTarget, crossMoveGrace — onto a single serial executor). Keep synchronous entry points (acquireFence, releaseFence, beginAction, endAction, noteCrossSpaceMove, setPendingLaunchTarget) safe via refLock or migrate callers to async.
2) Move AXWindowOracle.windowIDs(pid:) calls in rejectedWindowSweep(), adoptUntrackedTileables(), and handleWindowMoved() off the cooperative pool onto a dedicated utility DispatchQueue (bridged via withCheckedContinuation).
3) Add a concurrency stress test (parallel handleWindowDestroyed + rejectedWindowSweep + handleWindowMoved) and verify `swift test` and `swift test --sanitize=thread` pass with 0 race warnings.
```

### 2. [P0] Guard `StateValidator` Timer Overlap & Offload AX Pruning
```
Goal: Prevent the 5-hour validation stall and 1,388 MB heap spike caused by overlapping StateValidator ticks piling up full WindowManagerState snapshots behind blocking AX calls.
Scope:
1) In grid-server/Sources/GridServer/Grid/StateValidator.swift, add an in-flight overlap guard (e.g. `isValidating` flag or single-slot coalescing) in `start()` so a new 30s tick is skipped (and logged as `validate.skip.busy`) while a previous `validate()` is still running; fetch `stateProvider.getState()` only after claiming the slot.
2) Run `AXWindowOracle.windowIDs(pid:)` in `pruneAXOrphanedWindows` on a dedicated non-cooperative DispatchQueue so a beachballing app cannot stall the Swift cooperative pool.
3) Add unit tests verifying overlapping ticks are coalesced without queueing and `srv.alive` never bursts faster than the configured cadence. Run `swift test`.
```

### 3. [P1] Cut `StateManager` 3s Poll CPU Churn & Fix `#60` Zombie Resurrection
```
Goal: Eliminate the primary driver of ~220 min CPU / 14 days and the 4,584 `warn.poll.readd` zombie resurrections.
Scope:
1) In grid-server/Sources/GridServer/StateManager.swift (`applyPollResults`, ~line 1618): when `GraceWindowPolicy.isResurrection(...)` is true, log `warn.poll.readd` and `continue` instead of calling `addWindowFromPoll` and resurrecting the tombstoned window.
2) In `updateWindowFromPoll` (~line 1722): bound and batch `window.role == nil` AX re-queries per PID with exponential backoff (matching SweepBackoffPolicy) and move blocking AX off the `StateManager` actor onto a dedicated queue.
3) Batch `SLSCopySpacesForWindows` once per poll tick for all tracked window IDs instead of calling `querySLSSpaces(for:)` 1-by-1 (~225 SkyLight IPCs every 3s).
4) Add an overlap guard to `startPolling(interval:)` (~line 1554) and skip polling while screen is locked/asleep.
5) Add unit tests for tombstone skip on resurrection and batched space lookup. Run `swift test`.
```

### 4. [P1] Fix `ApplicationObserver` Wasted AX IPC & Unbounded Main-Thread Timeouts
```
Goal: Eliminate 1 wasted cross-process AX IPC per notification and the 2,354 `ax.fail` (-25204) main-thread stalls during observer registration.
Scope:
1) In grid-server/Sources/GridServer/ApplicationObserver.swift (`getWindowID`, ~line 295): remove the dead `AXUIElementCopyAttributeValue(element, kAXWindowAttribute, ...)` check (kAXWindowAttribute returns an AXUIElement, never UInt32) and call `_AXUIElementGetWindow` directly.
2) Replace raw `AXUIElementCreateApplication(pid)` at lines 58 and 164 with `makeAppElement(pid:)` so the 0.5s messaging timeout applies.
3) In `observe(stateManager:)` (~line 64): abort the notification registration loop on the first `.cannotComplete` (-25204) instead of burning up to 8 consecutive timeouts on an unresponsive/launching app.
4) Add unit tests for registration short-circuit policy and run `swift test`.
```

### 5. [P1] Harden `SocketServer` Against FD-Reuse Races, Stalled Clients & Unbounded Buffers
```
Goal: Fix concurrency and DoS/stall bugs in Unix socket IPC.
Scope:
1) In grid-server/Sources/GridServer/SocketServer.swift: remove the fd from `clientSockets` synchronously under lock BEFORE calling `close(socket)`, and check fd membership under lock before writing on `writeQueue` so a closed-and-reused fd never receives a stale client's response.
2) Cap per-client `buffer` size in `handleClient` (e.g. 16 MB; close on overflow and log `sock.err`).
3) Set `SO_SNDTIMEO` on accepted client sockets and snapshot `clientSockets` before iterating in `broadcast()` so a stalled reader cannot deadlock `socketQueue` or block other clients' RPC replies.
4) Guard `isRunning` with atomic/lock protection.
5) Add unit tests covering concurrent close+send, oversized frame rejection, and stalled-client broadcast isolation. Run `swift test`.
```

### 6. [P2] Reduce 300ms Sweep & Border Sync Overhead
```
Goal: Reduce idle CPU and redundant border rebuilds (~17.6k `bdr.rebuild` and ~33k `bdr.refresh` post-Oct-15).
Scope:
1) In grid-server/Sources/GridServer/Grid/GridReconciler.swift: change `startSweepTimer()` QoS from `.userInteractive` to `.utility`, fetch `wmState` once per tick and pass it to `focusSweep` + `rejectedWindowSweep` (skip `rejectedWindowSweep` work when all rejected windows are in backoff).
2) In `handleFocusChanged` (~line 1425) and `focusSweep` (~line 657): remove the redundant `borderRenderer?.updateFocus(...)` call immediately preceding `syncBordersForSpace(...)` (which already delivers `focusedWindowID` atomically via `setCellAssignments`).
3) In `syncBordersForSpace` (~line 1924): remove the dead `_ = GridLayout.calculateLayoutWithRatios(...)` computation and avoid double `MainActor.run` hops.
4) Verify existing border and reconciler tests pass (`swift test`).
```

### 7. [P2] Fix `FocusStealGuard` Background AppKit Call & 7/8 Failure Rate
```
Goal: Fix `FocusStealGuard` thread-safety violation and improve focus-steal recovery (currently 7/8 `fixed: false` in logs).
Scope:
1) In grid-server/Sources/GridServer/WindowManipulator.swift (`scheduleStealCheck`, ~line 695): replace background-thread `NSWorkspace.shared.frontmostApplication?.processIdentifier` with `appIsFrontmost(pid:)`.
2) Investigate why 7/8 retries returned `fixed: false` (e.g. `verifyDelay` 150ms vs app re-key timing, missing `kAXFocusedAttribute` / `_SLPSSetFrontProcessWithOptions` ordering, or non-AX stealing windows).
3) Add unit tests in FocusStealGuard tests covering the updated retry policy and run `swift test`.
```

### 8. [P2] Fix `GridCLI` `RPCClient` Syscall Overhead & `MCPServer` Active-Space Bug
```
Goal: Fix 1-byte `read()` loops, partial writes, and wrong-space cell screenshots in `GridCLI`.
Scope:
1) In grid-server/Sources/GridCLI/RPCClient.swift: replace 1-byte `read()` in `readLine()` with chunked 8 KB buffered reads, use a full-write loop handling partial writes and `EINTR`, and set `SO_NOSIGPIPE` on the client socket.
2) In grid-server/Sources/GridCLI/MCPServer.swift (`windowIdForCell`, ~line 692): look up the cell in the currently active space (from `metadata.get` / active display) instead of iterating `spaces.values` in arbitrary dictionary order.
3) Replace full `dump` calls inside `waitForTitle` (~line 542) and `windowInfo` (~line 606) with a targeted single-window query if available (or add `window.get` RPC).
4) Add unit tests for buffered `RPCClient` framing and active-space cell resolution. Run `swift test`.
```
