//
// ApplicationObserver.swift
// GridServer
//
// Manages AX observer for one application's window events
//

import Foundation
import ApplicationServices

// MARK: - AX .apiDisabled Diagnostic Cooldown Gate

/// Thread-safe per-PID cooldown gate for rate-limited AX `.apiDisabled` (-25211)
/// diagnostics. Prevents log flooding across 3s poll ticks while ensuring disabled
/// AX access is surfaced loudly instead of silently leaving windows `role == nil`.
final class AXDisabledDiagnosticGate: @unchecked Sendable {
    static let defaultCooldown: CFAbsoluteTime = 60.0

    private let lock = NSLock()
    private let cooldown: CFAbsoluteTime
    private var lastLoggedAt: [pid_t: CFAbsoluteTime] = [:]

    init(cooldown: CFAbsoluteTime = defaultCooldown) {
        self.cooldown = cooldown
    }

    /// Returns true when `error` is `.apiDisabled` and `pid` has not been logged
    /// within `cooldown`, recording `now` on an allowed emission.
    func shouldLog(
        error: AXError,
        pid: pid_t,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Bool {
        guard error == .apiDisabled else { return false }
        return lock.withLock {
            if let last = lastLoggedAt[pid], (now - last) < cooldown {
                return false
            }
            lastLoggedAt[pid] = now
            return true
        }
    }

    /// Remove tracking for a terminated PID so reused PIDs start fresh.
    func remove(pid: pid_t) {
        lock.withLock {
            _ = lastLoggedAt.removeValue(forKey: pid)
        }
    }

    /// Clear all tracked cooldown timestamps.
    func reset() {
        lock.withLock {
            lastLoggedAt.removeAll()
        }
    }
}

// MARK: - Observer Give-Up Recovery Tracker

/// Tracks PIDs whose AX observer registration exhausted retries (`giveUp`) so
/// activating the app later can retry registration after a bounded cooldown
/// instead of leaving the app permanently unobserved.
struct ObserverRecoveryTracker {
    static let defaultCooldown: CFAbsoluteTime = 30.0

    private let cooldown: CFAbsoluteTime
    private var failedAt: [pid_t: CFAbsoluteTime] = [:]

    init(cooldown: CFAbsoluteTime = defaultCooldown) {
        self.cooldown = cooldown
    }

    /// Record that observer registration hit `giveUp` for `pid` at `now`.
    mutating func recordGiveUp(pid: pid_t, at now: CFAbsoluteTime) {
        failedAt[pid] = now
    }

    /// Whether `pid` is currently tracked as having failed observer registration.
    func isFailed(pid: pid_t) -> Bool {
        failedAt[pid] != nil
    }

    /// Decide whether activating `pid` at `now` should retry observer registration.
    /// Consumes the failed record when returning true (a subsequent `giveUp` will
    /// record a fresh timestamp and start a new cooldown window).
    mutating func shouldRetryOnActivation(
        pid: pid_t,
        hasObserver: Bool,
        inFlight: Bool,
        now: CFAbsoluteTime
    ) -> Bool {
        if hasObserver {
            failedAt.removeValue(forKey: pid)
            return false
        }
        guard !inFlight else { return false }
        guard let gaveUpAt = failedAt[pid] else { return false }
        guard (now - gaveUpAt) >= cooldown else { return false }
        failedAt.removeValue(forKey: pid)
        return true
    }

    /// Clear failure state for `pid` (observer installed or app terminated).
    mutating func clear(pid: pid_t) {
        failedAt.removeValue(forKey: pid)
    }

    /// Clear all tracked failure state (shutdown or full observer rebuild).
    mutating func clearAll() {
        failedAt.removeAll()
    }
}

/// Manages AX accessibility observer for a single application
class ApplicationObserver {
    let pid: pid_t
    let appName: String?
    private var observer: AXObserver?
    weak var stateManager: StateManager?

    // Notification types we observe
    static let observedNotifications: [CFString] = [
        kAXCreatedNotification as CFString,
        kAXUIElementDestroyedNotification as CFString,
        kAXFocusedWindowChangedNotification as CFString,
        kAXWindowMovedNotification as CFString,
        kAXWindowResizedNotification as CFString,
        kAXWindowMiniaturizedNotification as CFString,
        kAXWindowDeminiaturizedNotification as CFString,
        kAXTitleChangedNotification as CFString
    ]

    init(pid: pid_t, appName: String? = nil) {
        self.pid = pid
        self.appName = appName ?? "Unknown"
    }

    struct RegistrationResult: Equatable {
        let successCount: Int
        let attemptedCount: Int
        let abortedOnTimeout: Bool
    }

    /// Whether an AXObserverAddNotification error indicates the target app is
    /// unresponsive/launching (.cannotComplete / -25204) so remaining
    /// registrations in this pass should be skipped instead of burning
    /// consecutive timeouts.
    static func shouldAbortRegistration(on error: AXError) -> Bool {
        return error == .cannotComplete
    }

    /// Register notifications via `register`, short-circuiting on the first
    /// `.cannotComplete` (-25204) to avoid burning consecutive main-thread
    /// timeouts on an unresponsive or launching app.
    static func registerNotifications(
        _ notifications: [CFString] = observedNotifications,
        register: (CFString) -> AXError,
        onFailure: (CFString, AXError) -> Void = { _, _ in }
    ) -> RegistrationResult {
        var successCount = 0
        var attemptedCount = 0
        var abortedOnTimeout = false

        for notification in notifications {
            attemptedCount += 1
            let result = register(notification)
            if result == .success {
                successCount += 1
            } else {
                onFailure(notification, result)
                if shouldAbortRegistration(on: result) {
                    abortedOnTimeout = true
                    break
                }
            }
        }

        return RegistrationResult(
            successCount: successCount,
            attemptedCount: attemptedCount,
            abortedOnTimeout: abortedOnTimeout
        )
    }

    /// Start observing this application's windows
    func observe(stateManager: StateManager) -> Bool {
        self.stateManager = stateManager

        // Create AX observer for this PID
        var observerRef: AXObserver?
        let error = AXObserverCreate(pid, axNotificationCallback, &observerRef)

        guard error == .success, let observerRef = observerRef else {
            Task {
                JSONLogger.shared.log("ax.fail", data: [
                    "op": "create_observer",
                    "pid": pid,
                    "app": appName ?? "unknown",
                    "err": error.rawValue
                ])
            }
            return false
        }

        self.observer = observerRef

        // Get application AX element with bounded messaging timeout
        let appElement = makeAppElement(pid: pid)

        // Register for each notification type, aborting on the first
        // .cannotComplete (-25204) instead of burning consecutive timeouts.
        let context = Unmanaged.passUnretained(self).toOpaque()
        let registration = Self.registerNotifications(
            register: { notification in
                AXObserverAddNotification(
                    observerRef,
                    appElement,
                    notification,
                    context
                )
            },
            onFailure: { notification, result in
                Task {
                    JSONLogger.shared.log("ax.fail", data: [
                        "op": "register_notif",
                        "notif": notification as String,
                        "err": result.rawValue
                    ])
                }
            }
        )
        let successCount = registration.successCount

        guard successCount > 0 else {
            Task {
                JSONLogger.shared.log("ax.fail", data: [
                    "op": "register_notifs",
                    "msg": "no notifications registered"
                ])
            }
            return false
        }

        // Add observer to main run loop
        let runLoopSource = AXObserverGetRunLoopSource(observerRef)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)

        Task {
            JSONLogger.shared.log("ax.observer.create", data: [
                "pid": pid,
                "app": appName ?? "?",
                "notifs": "\(successCount)/\(Self.observedNotifications.count)"
            ])
        }

        return true
    }

    /// Stop observing (cleanup)
    func stopObserving() {
        guard let observer = observer else { return }

        let runLoopSource = AXObserverGetRunLoopSource(observer)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)

        self.observer = nil

        Task {
            JSONLogger.shared.log("ax.observer.stop", data: [
                "pid": pid,
                "app": appName ?? "unknown"
            ])
        }
    }

    /// Handle AX notification callback
    func handleNotification(element: AXUIElement, notification: CFString, seq: UInt64 = 0) async {
        let notifName = notification as String

        // For AXCreated, check element role to avoid processing non-window elements
        if notifName == kAXCreatedNotification as String {
            var roleValue: CFTypeRef?
            let roleResult = AXUIElementCopyAttributeValue(
                element,
                kAXRoleAttribute as CFString,
                &roleValue
            )
            if roleResult == .success, let role = roleValue as? String {
                if role != "AXWindow" {
                    return
                }
            } else {
                // Can't determine role - skip to be safe
                return
            }
        }

        // For AXUIElementDestroyed, the element is already dead — can't query role.
        // Instead, try to get the window ID. If it fails, it wasn't a tracked window.
        if notifName == kAXUIElementDestroyedNotification as String {
            guard getWindowID(from: element) != nil else {
                return
            }
        }

        let source = EventSource.axObserver(pid: pid, appName: appName ?? "Unknown")

        // Handle focus notification - element is the window that gained focus
        if notifName == kAXFocusedWindowChangedNotification as String {
            // The callback element IS the focused window, get its ID directly
            guard let windowID = getWindowID(from: element) else {
                // Fallback: try querying the app element for focused window
                let appElement = makeAppElement(pid: pid)
                let (focusedWindow, axError) = getFocusedWindowWithError(from: appElement)
                guard let focusedWindow = focusedWindow,
                      let fallbackWindowID = getWindowID(from: focusedWindow) else {
                    JSONLogger.shared.log("ax.fail", data: [
                        "op": "get_focused_window",
                        "notif": notifName,
                        "app": appName ?? "unknown",
                        "axErr": axError?.rawValue ?? -1
                    ])
                    return
                }
                let focusState = FocusState(
                    windowID: fallbackWindowID,
                    spaceID: 0,
                    displayUUID: "",
                    trigger: .windowActivated,
                    seq: seq
                )
                await EventRouter.shared.route(.focusChanged(focusState), from: source)
                return
            }

            let focusState = FocusState(
                windowID: windowID,
                spaceID: 0,
                displayUUID: "",
                trigger: .windowActivated,
                seq: seq
            )
            let event = StateEvent.focusChanged(focusState)
            await EventRouter.shared.route(event, from: source)
            return
        }

        // Extract window ID from AX element for other notifications
        guard let windowID = getWindowID(from: element) else {
            // Sample 1-in-N: AX events fire constantly on transient elements
            // (AXTitleChanged, AXWindowMoved, AXWindowResized) where window ID
            // resolution is expected to fail and there's nothing to act on.
            let (shouldLog, total) = Self.recordGetWindowIDFail()
            if shouldLog {
                JSONLogger.shared.log("ax.fail", data: [
                    "op": "get_window_id",
                    "notif": notifName,
                    "sampled": "1/\(Self.getWindowIDFailSampleN)",
                    "totalSeen": total
                ])
            }
            return
        }

        // Route to EventRouter based on notification type
        switch notifName {
        case kAXCreatedNotification:
            let event = StateEvent.windowCreated(windowID: windowID, pid: pid)
            await EventRouter.shared.route(event, from: source)

        case kAXUIElementDestroyedNotification:
            let event = StateEvent.windowDestroyed(windowID: windowID)
            await EventRouter.shared.route(event, from: source)

        case kAXWindowMovedNotification:
            if let frame = getWindowFrame(from: element) {
                let event = StateEvent.windowMoved(windowID: windowID, frame: frame)
                await EventRouter.shared.route(event, from: source)
            }

        case kAXWindowResizedNotification:
            if let frame = getWindowFrame(from: element) {
                let event = StateEvent.windowResized(windowID: windowID, frame: frame)
                await EventRouter.shared.route(event, from: source)
            }

        case kAXWindowMiniaturizedNotification:
            let event = StateEvent.windowMinimized(windowID: windowID)
            await EventRouter.shared.route(event, from: source)

        case kAXWindowDeminiaturizedNotification:
            let event = StateEvent.windowDeminimized(windowID: windowID)
            await EventRouter.shared.route(event, from: source)

        case kAXTitleChangedNotification:
            if let title = getWindowTitle(from: element) {
                let event = StateEvent.windowTitleChanged(windowID: windowID, title: title)
                await EventRouter.shared.route(event, from: source)
            }

        default:
            break
        }
    }

    // MARK: - AX Property Helpers

    /// Get the focused window element from an application element (with error info)
    private func getFocusedWindowWithError(from appElement: AXUIElement) -> (AXUIElement?, AXError?) {
        var focusedWindow: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &focusedWindow
        )
        guard error == .success else { return (nil, error) }
        // Unwrap before downcasting: force-casting the Optional directly can
        // never yield nil, so a non-AXUIElement payload would trap. Report a
        // type mismatch as .failure rather than .success, so the caller's
        // ax.fail event is not stamped with kAXErrorSuccess.
        guard let value = focusedWindow,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return (nil, .failure)
        }
        // CFGetTypeID above is the check that licenses this; a conditional cast
        // to a CF type here is what the compiler flags as never-nil.
        return (unsafeBitCast(value, to: AXUIElement.self), nil)
    }

    // MARK: - Log Sampling

    private static let getWindowIDFailSampleN: UInt64 = 100
    private static let getWindowIDFailLock = NSLock()
    private static var getWindowIDFailCount: UInt64 = 0

    private static func recordGetWindowIDFail() -> (shouldLog: Bool, total: UInt64) {
        getWindowIDFailLock.lock()
        defer { getWindowIDFailLock.unlock() }
        getWindowIDFailCount &+= 1
        let total = getWindowIDFailCount
        return (total % getWindowIDFailSampleN == 1, total)
    }

    private func getWindowID(from element: AXUIElement) -> UInt32? {
        var cgWindowID: UInt32 = 0
        let result = _AXUIElementGetWindow(element, &cgWindowID)

        return result == .success ? cgWindowID : nil
    }

    private func getWindowFrame(from element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?

        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let posValue = position,
              let sizeValue = size else {
            return nil
        }

        var point = CGPoint.zero
        var dimensions = CGSize.zero

        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &dimensions) else {
            return nil
        }

        return CGRect(origin: point, size: dimensions)
    }

    private func getWindowTitle(from element: AXUIElement) -> String? {
        var title: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &title)

        return error == .success ? (title as? String) : nil
    }
}

// MARK: - Global AX Callback Function

private func axNotificationCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) -> Void {
    guard let refcon = refcon else {
        print("[ERROR] AX callback: refcon is nil")
        return
    }

    let appObserver = Unmanaged<ApplicationObserver>.fromOpaque(refcon).takeUnretainedValue()
    // #17: stamp the focus sequence HERE — the AX callback fires in-order on the
    // main run loop. The Task{} below can then reorder events on the global
    // executor, but the stamp preserves arrival order for the apply-side gate.
    let seq = FocusEventSequence.next()
    Task {
        await appObserver.handleNotification(element: element, notification: notification, seq: seq)
    }
}

// MARK: - Private AX API

// Private function to get CGWindowID from AXUIElement
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<UInt32>) -> AXError
