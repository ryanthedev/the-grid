//
// WindowManipulator.swift
// GridServer
//
// Helper functions for manipulating windows (position, size, space, display)
//

import Foundation
import CoreGraphics
import AppKit

/// Context object for window manipulation operations
/// Passed through manipulation methods to provide state and enable immediate state updates
struct ManipulationContext {
    let windowID: UInt32
    let pid: pid_t
    var frame: CGRect?

    // Use shared StateManager - can be extended later if needed
    var stateManager: StateManager { StateManager.shared }

    init(windowID: UInt32, pid: pid_t, frame: CGRect? = nil) {
        self.windowID = windowID
        self.pid = pid
        self.frame = frame
    }

    /// Create context from window state lookup
    static func from(windowID: UInt32) async -> ManipulationContext? {
        let state = await StateManager.shared.getState()
        guard let windowState = state.windows[String(windowID)] else {
            return nil
        }
        return ManipulationContext(
            windowID: windowID,
            pid: windowState.pid,
            frame: windowState.frame
        )
    }
}

/// Helper class for window manipulation operations
// @unchecked Sendable: connectionID is write-once at init;
// all AX/SkyLight calls are safe to issue from any thread.
class WindowManipulator: @unchecked Sendable {
    private let connectionID: Int32

    init(connectionID: Int32) {
        self.connectionID = connectionID
    }

    // MARK: - AX Element Lookup

    /// Get the AXUIElement for a window given its window ID and owner PID
    func getAXElement(pid: pid_t, windowID: UInt32) -> AXUIElement? {
        let app = makeAppElement(pid: pid)

        // Get all windows for the application
        var windowsValue: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue)

        guard result == .success, let windows = windowsValue as? [AXUIElement] else {
            JSONLogger.shared.log("ax.fail", data: ["pid": pid, "reason": "windows_list"])
            return nil
        }

        // Find the window that matches our window ID
        for window in windows {
            if let wid = getWindowID(from: window), wid == windowID {
                return window
            }
        }

        // Fallback: a single AX window whose own CG ID is UNRESOLVABLE (or equals
        // the queried ID) is ambiguous — assume the queried ID refers to it
        // (handles apps like Ghostty where SkyLight reports phantom window IDs
        // but AX exposes one real window that does not resolve back to a CG ID).
        //
        // But when that single AX window DOES resolve to a concrete DIFFERENT
        // id, the queried window is a distinct phantom — substituting it would
        // land the manipulation on the app's real window while state is written
        // under the phantom id (#15). Reuse the exact StateManager guard from
        // commit 1cf354e (do not fork) and log when the fallback fires.
        if windows.count == 1 {
            var soleWindowID: UInt32 = 0
            let resolved = _AXUIElementGetWindow(windows[0], &soleWindowID)
            if StateManager.shouldUseSoleWindowFallback(
                resolved: resolved,
                soleWindowID: soleWindowID,
                queriedID: windowID
            ) {
                JSONLogger.shared.log("ax.fallback", data: [
                    "pid": pid,
                    "wid": windowID,
                    "resolved": soleWindowID,
                    "op": "getAXElement",
                ])
                return windows[0]
            }
            JSONLogger.shared.log("ax.fail", data: [
                "pid": pid, "wid": windowID, "reason": "sole_window_phantom", "resolved": soleWindowID,
            ])
            return nil
        }

        JSONLogger.shared.log("ax.fail", data: ["pid": pid, "wid": windowID, "reason": "not_in_list"])
        // Note: Don't call handleWindowDestroyed - window still exists, just can't be found by AX ID
        return nil
    }

    /// Get window ID from AX element
    private func getWindowID(from element: AXUIElement) -> UInt32? {
        var windowID: UInt32 = 0
        let result = _AXUIElementGetWindow(element, &windowID)
        return result == .success ? windowID : nil
    }

    // MARK: - Window Frame Manipulation (AX API)

    /// Set window position via AX API
    func setWindowPosition(element: AXUIElement, point: CGPoint) -> Bool {
        var mutablePoint = point
        let axValue = AXValueCreate(.cgPoint, &mutablePoint)!

        let result = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, axValue)

        if result != AXError.success {
            JSONLogger.shared.log("ax.fail", data: ["op": "position", "err": result.rawValue, "x": point.x, "y": point.y])
            return false
        }

        return true
    }

    /// Set window size via AX API
    func setWindowSize(element: AXUIElement, size: CGSize) -> Bool {
        var mutableSize = size
        let axValue = AXValueCreate(.cgSize, &mutableSize)!

        let result = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, axValue)

        if result != AXError.success {
            JSONLogger.shared.log("ax.fail", data: ["op": "size", "err": result.rawValue, "w": size.width, "h": size.height])
            return false
        }

        return true
    }

    /// Returns true if the window's AX size attribute can be set.
    /// Fixed-size windows (e.g. the iOS Simulator, which keeps a device aspect
    /// ratio) report the size attribute as non-settable and return
    /// kAXErrorFailure if asked to resize. On query failure we assume settable
    /// to preserve the prior best-effort behavior.
    func isSizeSettable(element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &settable)
        guard err == .success else { return true }
        return settable.boolValue
    }

    /// Set both window position and size via AX API
    func setWindowFrame(element: AXUIElement, frame: CGRect) -> Bool {
        // Set position and size separately
        let positionSuccess = setWindowPosition(element: element, point: frame.origin)

        // Skip sizing fixed-size windows (e.g. iOS Simulator). Attempting it
        // returns kAXErrorFailure, which would be logged as ax.fail and counted
        // as a placement failure (layout.apply.ax_partial), even though there is
        // nothing wrong — the window simply keeps its natural size in the cell.
        if !isSizeSettable(element: element) {
            JSONLogger.shared.log("win.size.fixed", data: ["w": frame.size.width, "h": frame.size.height])
            return positionSuccess
        }

        let sizeSuccess = setWindowSize(element: element, size: frame.size)

        return positionSuccess && sizeSuccess
    }

    // MARK: - Context-Based Frame Manipulation

    /// Move window to position using context - updates state immediately on success
    func moveWindow(context: ManipulationContext, to point: CGPoint) async -> Bool {
        guard let element = getAXElement(pid: context.pid, windowID: context.windowID) else {
            return false
        }
        let result = setWindowPosition(element: element, point: point)
        if result {
            let currentSize = context.frame?.size ?? CGSize(width: 100, height: 100)
            let newFrame = CGRect(origin: point, size: currentSize)
            await context.stateManager.setWindowFrame(context.windowID, frame: newFrame)

            // Verify actual position vs requested (detect drift from display scaling)
            let driftThreshold: CGFloat = 2.0
            var actualPosition: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &actualPosition) == .success,
               let axValue = actualPosition {
                var actualPoint = CGPoint.zero
                if AXValueGetValue(axValue as! AXValue, .cgPoint, &actualPoint) {
                    let driftX = abs(actualPoint.x - point.x)
                    let driftY = abs(actualPoint.y - point.y)
                    if driftX > driftThreshold || driftY > driftThreshold {
                        JSONLogger.shared.log("pos.drift", data: [
                            "wid": context.windowID,
                            "req": ["x": point.x, "y": point.y],
                            "actual": ["x": actualPoint.x, "y": actualPoint.y],
                            "drift": ["x": driftX, "y": driftY]
                        ])
                    }
                }
            }
        }
        return result
    }

    /// Resize window using context - updates state immediately on success
    func resizeWindow(context: ManipulationContext, to size: CGSize) async -> Bool {
        guard let element = getAXElement(pid: context.pid, windowID: context.windowID) else {
            return false
        }
        let result = setWindowSize(element: element, size: size)
        if result {
            let currentOrigin = context.frame?.origin ?? CGPoint.zero
            let newFrame = CGRect(origin: currentOrigin, size: size)
            await context.stateManager.setWindowFrame(context.windowID, frame: newFrame)
        }
        return result
    }

    /// Set window frame using context - updates state immediately on success
    func setWindowFrame(context: ManipulationContext, frame: CGRect) async -> Bool {
        guard let element = getAXElement(pid: context.pid, windowID: context.windowID) else {
            return false
        }
        let result = setWindowFrame(element: element, frame: frame)
        if result {
            await context.stateManager.setWindowFrame(context.windowID, frame: frame)
        }
        return result
    }

    /// Set the AX minimized attribute on a window.
    ///
    /// Replaces the previous MSS implementation. MSS required SIP to be
    /// partially disabled and never completed a handshake in practice, so both
    /// minimize and unminimize silently returned false with no fallback path.
    /// kAXMinimizedAttribute is settable through plain Accessibility — no
    /// private APIs, no SIP requirement.
    func setWindowMinimized(pid: pid_t, windowID: UInt32, minimized: Bool) -> Bool {
        guard let element = getAXElement(pid: pid, windowID: windowID) else {
            JSONLogger.shared.log("ax.fail", data: [
                "op": minimized ? "minimize" : "unminimize",
                "reason": "no_ax_element",
                "wid": windowID,
            ])
            return false
        }

        let result = AXUIElementSetAttributeValue(
            element,
            kAXMinimizedAttribute as CFString,
            minimized as CFBoolean
        )

        if result != AXError.success {
            JSONLogger.shared.log("ax.fail", data: [
                "op": minimized ? "minimize" : "unminimize",
                "err": result.rawValue,
                "wid": windowID,
            ])
            return false
        }

        return true
    }

    /// Raise a window to the front of its app's window stack without moving
    /// keyboard focus. Replaces the MSS orderWindowToFront primitive.
    ///
    /// Caveat worth knowing: kAXRaiseAction raises within the owning
    /// application only. MSS could reorder across applications; AX cannot.
    ///
    /// SLSOrderWindow is NOT the way back. Probed on macOS 26.2: it returns
    /// error 1000 on every window owned by another process (and 0 only on our
    /// own), so it refuses cross-app ordering outright rather than silently
    /// no-op'ing. The transaction form fails too. If cross-app ordering is
    /// wanted, the untested lead is the SLPS path already used by
    /// `focusWindow` below — SLPSSetFrontProcessWithOptions plus a synthetic
    /// activation event — not a scripting addition and not SLSOrderWindow.
    func raiseWindow(pid: pid_t, windowID: UInt32) -> Bool {
        guard let element = getAXElement(pid: pid, windowID: windowID) else {
            JSONLogger.shared.log("ax.fail", data: [
                "op": "raise", "reason": "no_ax_element", "wid": windowID,
            ])
            return false
        }

        let result = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        if result != AXError.success {
            JSONLogger.shared.log("ax.fail", data: [
                "op": "raise", "err": result.rawValue, "wid": windowID,
            ])
            return false
        }
        return true
    }

    /// Query the AX minimized attribute. Returns nil when the window has no
    /// reachable AX element or does not expose the attribute.
    func isWindowMinimized(pid: pid_t, windowID: UInt32) -> Bool? {
        guard let element = getAXElement(pid: pid, windowID: windowID) else { return nil }

        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            element,
            kAXMinimizedAttribute as CFString,
            &value
        )
        guard result == .success, let minimized = value as? Bool else { return nil }
        return minimized
    }

    /// Minimize window using context - updates state immediately on success
    func minimizeWindow(context: ManipulationContext) async -> Bool {
        let result = setWindowMinimized(
            pid: context.pid,
            windowID: context.windowID,
            minimized: true
        )
        if result {
            await context.stateManager.setWindowMinimized(context.windowID, minimized: true)
        }
        return result
    }

    /// Unminimize window using context - updates state immediately on success
    func unminimizeWindow(context: ManipulationContext) async -> Bool {
        let result = setWindowMinimized(
            pid: context.pid,
            windowID: context.windowID,
            minimized: false
        )
        if result {
            await context.stateManager.setWindowMinimized(context.windowID, minimized: false)
        }
        return result
    }

    // MARK: - Space Manipulation

    /// Check if we need to use the compatibility workspace workaround
    private func needsCompatibilityWorkaround() -> Bool {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion

        if osVersion.majorVersion == 12 && osVersion.minorVersion >= 7 { return true }
        if osVersion.majorVersion == 13 && osVersion.minorVersion >= 6 { return true }
        if osVersion.majorVersion == 14 && osVersion.minorVersion >= 5 { return true }

        return osVersion.majorVersion >= 15
    }

    /// Create a CFArray of window IDs (matching yabai's cfarray_of_cfnumbers)
    private func createWindowArray(windowIDs: [UInt32]) -> CFArray {
        // Create CFNumbers for each window ID
        let cfNumbers: [CFNumber] = windowIDs.map { wid -> CFNumber in
            var id = wid
            return CFNumberCreate(nil, .sInt32Type, &id)!
        }

        // Convert to NSArray then to CFArray (Swift handles this correctly)
        let nsArray = cfNumbers as NSArray
        return nsArray as CFArray
        // Note: Swift auto-manages CF objects, no manual release needed
    }

    /// Get the current space ID for a window
    private func getWindowSpace(windowID: UInt32) -> UInt64? {
        // Create CFArray with single window ID
        let windowArray = createWindowArray(windowIDs: [windowID])
        // Note: Swift auto-manages CF objects

        // Query spaces for this window
        guard let spaceArray = SLSCopySpacesForWindows(connectionID, 0x7, windowArray) else {
            return nil
        }

        let count = CFArrayGetCount(spaceArray)
        guard count > 0 else { return nil }

        // Extract space ID from CFArray
        let spacePtr = CFArrayGetValueAtIndex(spaceArray, 0)
        let spaceNumber = Unmanaged<CFNumber>.fromOpaque(spacePtr!).takeUnretainedValue()

        var spaceValue: UInt64 = 0
        CFNumberGetValue(spaceNumber, .sInt64Type, &spaceValue)

        return spaceValue
    }

    /// Move window using compatibility workspace IDs (for modern macOS)
    private func moveWindowViaCompatibilityWorkspace(windowID: UInt32, spaceID: UInt64) -> Bool {
        JSONLogger.shared.log("sls.compat", data: ["wid": windowID, "sid": spaceID])

        // Use "grid" as magic constant (0x67726964)
        let compatID: Int32 = 0x67726964

        // Set space compatibility ID
        var result = SLSSpaceSetCompatID(connectionID, spaceID, compatID)

        if result != .success {
            JSONLogger.shared.log("err.sls", data: ["op": "set_compat", "err": result.rawValue, "sid": spaceID])
            return false
        }

        // Move window to workspace
        var wid = windowID
        result = SLSSetWindowListWorkspace(connectionID, &wid, 1, compatID)

        // Always clean up - reset compat ID to 0
        let resetResult = SLSSpaceSetCompatID(connectionID, spaceID, 0)
        if resetResult != .success {
            JSONLogger.shared.log("warn.sls", data: ["op": "reset_compat", "err": resetResult.rawValue])
        }

        if result != .success {
            JSONLogger.shared.log("err.sls", data: ["op": "workspace", "err": result.rawValue, "wid": windowID])
            return false
        }

        return true
    }

    /// Move window using direct SLSMoveWindowsToManagedSpace API
    private func moveWindowViaSkyLightAPI(windowID: UInt32, spaceID: UInt64) -> Bool {
        JSONLogger.shared.log("sls.move", data: ["wid": windowID, "sid": spaceID])

        // Create CFArray with proper kCFTypeArrayCallBacks
        let windowArray = createWindowArray(windowIDs: [windowID])
        // Note: Swift auto-manages CF objects

        // Call the API
        SLSMoveWindowsToManagedSpace(connectionID, windowArray, spaceID)

        return true
    }

    /// Move a window to a specific space
    func moveWindowToSpace(windowID: UInt32, spaceID: UInt64) -> Bool {
        let t0 = CFAbsoluteTimeGetCurrent()

        // Validate space type - don't allow moves to fullscreen spaces
        let spaceType = SLSSpaceGetType(connectionID, spaceID)

        if spaceType == SpaceType.fullscreen.rawValue {
            JSONLogger.shared.log("err.space", data: ["reason": "fullscreen", "sid": spaceID])
            return false
        }

        // Check current space
        let currentSpace = getWindowSpace(windowID: windowID)
        let t1 = CFAbsoluteTimeGetCurrent()

        if currentSpace == spaceID {
return true
        }

        // Direct SkyLight move. This used to branch on macOS version and try the
        // MSS scripting addition first, but that path required SIP to be
        // partially disabled and never completed a handshake in practice, so
        // every call already fell through to SkyLight. The branch is gone along
        // with MSS; both arms did the same thing.
        // Captured before the move so the async check can tell "the window
        // changed display" from "the target already is this display's current
        // space" (a window parked on an inactive space of the same display).
        let displayBefore = SLSCopyManagedDisplayForWindow(connectionID, windowID)
        let success = moveWindowViaSkyLightAPI(windowID: windowID, spaceID: spaceID)

        if !success {
            JSONLogger.shared.log("err.sls", data: ["op": "move"])
            return false
        }

        verifySLSMoveAsync(windowID: windowID, spaceID: spaceID, displayBefore: displayBefore)

        JSONLogger.shared.log("win.space.timing", data: [
            "wid": windowID,
            "method": "sls",
            "check_space_ms": Int((t1 - t0) * 1000),
            "total_ms": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000),
        ])

        return true
    }

    /// Verify a SkyLight space move without blocking the caller.
    ///
    /// `SLSMoveWindowsToManagedSpace` is asynchronous and exposes no synchronous
    /// success signal. The old confirm loop polled `SLSCopySpacesForWindows`
    /// with `usleep` for 100ms and logged every cross-space move in the history
    /// (48/48) as "unverified" -- while the window's next reported frame showed
    /// it on the target display every time. Probing showed why: with the
    /// calling thread blocked, neither the window's space list nor its managed
    /// display flipped within ~780ms, yet two seconds later both had. The move
    /// is only observable once this thread yields, so a synchronous wait can
    /// never confirm it and only delays the action.
    ///
    /// Verification therefore runs on a detached task: the caller returns
    /// immediately (the SLS path gives it nothing better to decide on, and it
    /// must not block a move the OS will honor), and the task logs
    /// `sls.move.confirmed` with which signal flipped first and when, or
    /// `warn.move.sls_unverified` if neither did inside the budget.
    ///
    /// Two signals: the window's space list containing the target, or the
    /// window's managed display having *changed* to one whose current space is
    /// the target. The display signal is only trusted on a change: before the
    /// move lands the query still returns the old display, and if the target
    /// happens to be that display's current space (window parked on an
    /// inactive space, moved to the active one) the test would pass without
    /// the move having happened.
    private static let verifyStepNanos: UInt64 = 25_000_000
    private static let verifyMaxAttempts = 24

    private func verifySLSMoveAsync(windowID: UInt32, spaceID: UInt64, displayBefore: CFString?) {
        Task.detached(priority: .utility) { [self] in
            let t0 = CFAbsoluteTimeGetCurrent()
            for attempt in 1...Self.verifyMaxAttempts {
                try? await Task.sleep(nanoseconds: Self.verifyStepNanos)
                let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                if windowSpaceList(windowID: windowID).contains(spaceID) {
                    JSONLogger.shared.log("sls.move.confirmed", data: ["wid": windowID, "sid": spaceID, "signal": "space", "attempts": attempt, "confirm_ms": ms])
                    return
                }
                if let d = SLSCopyManagedDisplayForWindow(connectionID, windowID),
                   displayBefore.map({ CFStringCompare($0, d, []) != .compareEqualTo }) ?? true,
                   SLSManagedDisplayGetCurrentSpace(connectionID, d) == spaceID {
                    JSONLogger.shared.log("sls.move.confirmed", data: ["wid": windowID, "sid": spaceID, "signal": "display", "attempts": attempt, "confirm_ms": ms])
                    return
                }
            }
            let actual = getWindowSpace(windowID: windowID)
            JSONLogger.shared.log("warn.move.sls_unverified", data: ["wid": windowID, "expected": spaceID, "actual": actual as Any, "attempts": Self.verifyMaxAttempts, "confirm_ms": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)])
        }
    }

    /// Every space SkyLight currently lists for the window. Verification must
    /// not look only at index 0: a window mid-move can be listed on both.
    private func windowSpaceList(windowID: UInt32) -> [UInt64] {
        let windowArray = createWindowArray(windowIDs: [windowID])
        guard let spaceArray = SLSCopySpacesForWindows(connectionID, 0x7, windowArray) else { return [] }
        var out: [UInt64] = []
        for i in 0..<CFArrayGetCount(spaceArray) {
            let num = Unmanaged<CFNumber>.fromOpaque(CFArrayGetValueAtIndex(spaceArray, i)!).takeUnretainedValue()
            var v: UInt64 = 0
            CFNumberGetValue(num, .sInt64Type, &v)
            out.append(v)
        }
        return out
    }

    // MARK: - Window Focus

    /// Returns true if the ProcessSerialNumber is non-zero (not kNoProcess).
    static func isValidPSN(_ psn: ProcessSerialNumber) -> Bool {
        psn.highLongOfPSN != 0 || psn.lowLongOfPSN != 0
    }

    /// Resolve and validate a ProcessSerialNumber for `pid`.
    /// Rejects non-positive PIDs, non-noErr lookup statuses, and zero PSNs so
    /// an invalid PSN is never passed to `_SLPSSetFrontProcessWithOptions`.
    static func resolveValidPSN(
        pid: pid_t,
        resolver: (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus = GetProcessForPID
    ) -> ProcessSerialNumber? {
        guard pid > 0 else { return nil }
        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        guard resolver(pid, &psn) == OSStatus(noErr) else { return nil }
        guard isValidPSN(psn) else { return nil }
        return psn
    }

    /// Result of checking whether a window exists in WindowServer and who owns it.
    enum WindowLiveness: Equatable {
        case live
        case ownerMismatch(actualPID: pid_t)
        case notFound
    }

    /// Check whether `windowID` currently exists in WindowServer and whether its
    /// WindowServer owner PID matches `expectedPID`. Distinguishes truly absent
    /// (closed/stale) windows from live windows hosted by an XPC/helper PID.
    static func checkLiveWindow(
        windowID: UInt32,
        expectedPID: pid_t,
        windowInfoLookup: (UInt32) -> [[String: Any]]? = { wid in
            CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]]
        }
    ) -> WindowLiveness {
        guard windowID != 0, expectedPID > 0 else { return .notFound }
        guard let infoList = windowInfoLookup(windowID),
              let info = infoList.first,
              let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else {
            return .notFound
        }
        if ownerPID != expectedPID {
            return .ownerMismatch(actualPID: ownerPID)
        }
        return .live
    }

    /// Verify that `windowID` currently exists in WindowServer and belongs to `expectedPID`.
    /// Prevents passing a closed or recycled window ID to `_SLPSSetFrontProcessWithOptions`.
    static func isLiveWindow(windowID: UInt32, expectedPID: pid_t) -> Bool {
        checkLiveWindow(windowID: windowID, expectedPID: expectedPID) == .live
    }

    /// Synthesize key window events using yabai's byte pattern
    /// This sends two events to make the window the key window
    private func makeKeyWindow(psn: UnsafePointer<ProcessSerialNumber>, windowID: UInt32) {
        // 0xf8 (248) byte event buffer - yabai pattern
        var eventBytes = [UInt8](repeating: 0, count: 0xf8)

        eventBytes[0x04] = 0xf8                      // Size field
        eventBytes[0x3a] = 0x10                      // Event type marker

        // Window ID at offset 0x3c (4 bytes, little-endian)
        withUnsafeBytes(of: windowID.littleEndian) { idBytes in
            for i in 0..<4 { eventBytes[0x3c + i] = idBytes[i] }
        }

        // Fill 0x20-0x2f with 0xff (identity/session marker)
        for i in 0x20...0x2f { eventBytes[i] = 0xff }

        // Post event type 0x01
        eventBytes[0x08] = 0x01
        eventBytes.withUnsafeMutableBufferPointer { buf in
            _ = SLPSPostEventRecordTo(psn, buf.baseAddress!)
        }

        // Post event type 0x02
        eventBytes[0x08] = 0x02
        eventBytes.withUnsafeMutableBufferPointer { buf in
            _ = SLPSPostEventRecordTo(psn, buf.baseAddress!)
        }
    }

    /// Focus window with yabai-style raise (handles same-app windows properly)
    /// Uses: _SLPSSetFrontProcessWithOptions + event synthesis + AXRaise
    private func focusWindowWithRaise(pid: pid_t, windowID: UInt32) -> FocusRaiseResult {
        // 0. Reject invalid PID / null window ID before any SLPS call.
        guard pid > 0, windowID != 0 else {
            JSONLogger.shared.log("warn.focus", data: ["reason": "invalid_target", "pid": pid, "wid": windowID])
            return .notIssued
        }

        // 1. Get and validate PSN from PID first (must be pid > 0, noErr, non-zero PSN)
        guard let psn = Self.resolveValidPSN(pid: pid) else {
            JSONLogger.shared.log("warn.focus", data: ["reason": "psn_fail", "pid": pid])
            return focusWindowFallback(pid: pid, windowID: windowID)
        }

        // 2. Verify window liveness before passing windowID to _SLPSSetFrontProcessWithOptions.
        // If the window is live under a different owner PID (e.g. XPC/helper-hosted window),
        // fall back to NSRunningApplication + AX rather than silently failing.
        switch Self.checkLiveWindow(windowID: windowID, expectedPID: pid) {
        case .live:
            break
        case .ownerMismatch(let actualPID):
            JSONLogger.shared.log("warn.focus", data: [
                "reason": "owner_pid_mismatch",
                "pid": pid,
                "owner_pid": actualPID,
                "wid": windowID,
            ])
            return focusWindowFallback(pid: pid, windowID: windowID)
        case .notFound:
            JSONLogger.shared.log("warn.focus", data: ["reason": "stale_window", "pid": pid, "wid": windowID])
            return .notIssued
        }

        // 2. Set front process with window context.
        // #21: capture the CGError instead of discarding it.
        var slpsFrontSucceeded = false
        withUnsafePointer(to: psn) { psnPtr in
            let err = SLPSSetFrontProcessWithOptions(psnPtr, windowID, kCPSUserGenerated)
            slpsFrontSucceeded = (err == .success)
        }
        if !slpsFrontSucceeded {
            JSONLogger.shared.log("warn.focus", data: ["reason": "slps_front_fail", "wid": windowID])
        }

        // 3. Synthesize key window events
        withUnsafePointer(to: psn) { psnPtr in
            makeKeyWindow(psn: psnPtr, windowID: windowID)
        }

        // 4. AX raise as final step (same order as yabai).
        // #21: a missing AX element means no raise happened — that is a real
        // failure, not a silent success.
        var axElementPresent = false
        var axRaiseSucceeded = false
        var windowConfirmedFront = false
        if let element = getAXElement(pid: pid, windowID: windowID) {
            axElementPresent = true
            let raiseErr = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            axRaiseSucceeded = (raiseErr == .success)
            if !axRaiseSucceeded {
                // Some apps (iPhone Mirroring) refuse AXRaise while already
                // active. Ask the app whether the window is front anyway.
                windowConfirmedFront = appIsFrontmost(pid: pid) && appFocusedWindowID(pid: pid) == windowID
                JSONLogger.shared.log("warn.focus", data: [
                    "reason": "ax_raise_fail", "wid": windowID,
                    "err": Int(raiseErr.rawValue), "confirmed": windowConfirmedFront,
                ])
            }
        } else {
            JSONLogger.shared.log("warn.focus", data: ["reason": "no_ax_element", "wid": windowID])
        }

        // #21: classify the real outcome instead of returning true unconditionally.
        return classifyFocusRaise(FocusRaiseOutcome(
            psnResolved: true,
            slpsFrontSucceeded: slpsFrontSucceeded,
            axElementPresent: axElementPresent,
            axRaiseSucceeded: axRaiseSucceeded,
            windowConfirmedFront: windowConfirmedFront
        ))
    }

    /// Fallback focus method (NSRunningApplication + AX)
    private func focusWindowFallback(pid: pid_t, windowID: UInt32) -> FocusRaiseResult {
        guard pid > 0, windowID != 0 else {
            return .notIssued
        }
        // Whether the app was asked to come forward. Without a raise this is
        // all that was issued, and it cannot confirm the window (#55).
        let activated = NSRunningApplication(processIdentifier: pid)?
            .activate(options: [.activateIgnoringOtherApps]) ?? false
        // #21: the AX raise is the only step whose outcome confirms focus
        // actually moved. A missing element / failed raise is a real failure.
        guard let element = getAXElement(pid: pid, windowID: windowID) else {
            JSONLogger.shared.log("warn.focus", data: ["reason": "fallback_no_ax_element", "wid": windowID])
            return activated ? .unconfirmed : .notIssued
        }
        let raiseErr = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        if raiseErr != .success {
            JSONLogger.shared.log("warn.focus", data: ["reason": "fallback_ax_raise_fail", "wid": windowID])
            return activated ? .unconfirmed : .notIssued
        }
        return .confirmed
    }

    /// Focus a window by raising it and activating its app
    /// Uses yabai-style event synthesis for reliable same-app window focus
    func focusWindow(pid: pid_t, windowID: UInt32) -> Bool {
        return raiseWindow(pid: pid, windowID: windowID) == .confirmed
    }

    /// focusWindow, reporting what was issued rather than only success (#55).
    func raiseWindow(pid: pid_t, windowID: UInt32) -> FocusRaiseResult {
        JSONLogger.shared.log("ax.focus", data: ["pid": pid, "wid": windowID])

        let seq = FocusRequestSequence.next()
        let result = focusWindowWithRaise(pid: pid, windowID: windowID)

        switch result {
        case .confirmed:
            scheduleStealCheck(pid: pid, windowID: windowID, seq: seq, retries: 0)
        case .unconfirmed:
            JSONLogger.shared.log("err.focus", data: ["wid": windowID, "issued": true])
        case .notIssued:
            JSONLogger.shared.log("err.focus", data: ["wid": windowID])
        }
        return result
    }

    private static let stealCheckQueue = DispatchQueue(label: "com.thegrid.focus.steal", qos: .userInteractive)

    /// Some apps (Island) re-key their own window after activation, undoing
    /// the raise. Look again shortly after; raise once more if it was undone.
    private func scheduleStealCheck(pid: pid_t, windowID: UInt32, seq: UInt64, retries: Int) {
        Self.stealCheckQueue.asyncAfter(deadline: .now() + FocusStealPolicy.verifyDelay) { [weak self] in
            guard let self = self else { return }
            let got = self.appFocusedWindowID(pid: pid)
            let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let isLatest = FocusRequestSequence.isLatest(seq)

            if retries > 0 {
                JSONLogger.shared.log("focus.steal.result", data: [
                    "wid": windowID, "got": Int(got ?? 0), "fixed": got == windowID
                ])
                return
            }
            guard FocusStealPolicy.shouldRetry(want: windowID, got: got, appIsFrontmost: frontPid == pid,
                                               isLatestRequest: isLatest, retriesSoFar: retries) else { return }

            JSONLogger.shared.log("focus.steal", data: ["wid": windowID, "got": Int(got ?? 0), "pid": pid])
            if let element = self.getAXElement(pid: pid, windowID: windowID) {
                AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
            _ = self.focusWindowWithRaise(pid: pid, windowID: windowID)
            self.scheduleStealCheck(pid: pid, windowID: windowID, seq: seq, retries: retries + 1)
        }
    }

    /// The window the app itself reports as focused, from its application element.
    private func appFocusedWindowID(pid: pid_t) -> UInt32? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(makeAppElement(pid: pid), kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value = value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return getWindowID(from: value as! AXUIElement)
    }

    /// The app's own AXFrontmost flag. Unlike NSWorkspace.frontmostApplication,
    /// it is current immediately after a front-process switch, without waiting
    /// for this process's runloop to deliver the activation notification.
    private func appIsFrontmost(pid: pid_t) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(makeAppElement(pid: pid), kAXFrontmostAttribute as CFString, &value) == .success
        else { return false }
        return (value as? Bool) ?? false
    }

    /// Focus a window using context - updates state immediately on success
    func focusWindow(context: ManipulationContext) async -> Bool {
        let result = focusWindow(pid: context.pid, windowID: context.windowID)
        if result {
            await context.stateManager.setFocusedWindow(context.windowID)
        }
        return result
    }

    // MARK: - Display Manipulation

    /// Move window to a specific display (and optionally position it)
    func moveWindowToDisplay(windowID: UInt32, displayUUID: String, position: CGPoint?, stateManager: StateManager) async -> Bool {
        // Find a space on the target display
        let state = await stateManager.getState()
        guard let targetSpace = state.spaces.values.first(where: { $0.displayUUID == displayUUID }) else {
            JSONLogger.shared.log("err.display", data: ["reason": "no_space", "uuid": displayUUID])
            return false
        }

        JSONLogger.shared.log("win.move", data: ["wid": windowID, "display": displayUUID, "sid": targetSpace.id])

        // First, move the window to a space on that display
        if !moveWindowToSpace(windowID: windowID, spaceID: targetSpace.id) {
            return false
        }

        // If a position was specified, set it
        if let position = position {
            // Get the window from state to find its PID
            guard let windowState = state.windows[String(windowID)],
                  let element = getAXElement(pid: windowState.pid, windowID: windowID) else {
                JSONLogger.shared.log("err.ax", data: ["op": "get_element", "wid": windowID])
                return false
            }

            // Set the position
            if !setWindowPosition(element: element, point: position) {
                JSONLogger.shared.log("warn.move", data: ["reason": "position_fail", "wid": windowID])
                return false
            }
        }

        // Re-query space assignment after successful move
        await stateManager.updateWindowSpacesPublic(windowID)

        return true
    }
}

// External C function for getting window ID from AX element
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<UInt32>) -> AXError

// MARK: - WindowController Conformance

extension WindowManipulator: WindowController {

    // Focus window via the WindowController port.
    // Wraps the synchronous focusWindow(pid:windowID:) as async.
    func focusWindow(windowID: UInt32, pid: pid_t) async -> Bool {
        return focusWindow(pid: pid, windowID: windowID)
    }

    // The same request, reporting what was issued (#55).
    func raiseWindow(windowID: UInt32, pid: pid_t) async -> FocusRaiseResult {
        return raiseWindow(pid: pid, windowID: windowID)
    }

    // Set window frame via the WindowController port.
    // Builds a ManipulationContext internally so callers do not depend on that type.
    func setWindowFrame(windowID: UInt32, pid: pid_t, frame: CGRect) async -> Bool {
        let context = ManipulationContext(windowID: windowID, pid: pid)
        return await setWindowFrame(context: context, frame: frame)
    }
}
