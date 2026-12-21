//
// InputSynthesizer.swift
// GridServer
//
// Synthesizes mouse and keyboard input via CGEvent. Lives in the server
// because this process already holds the Accessibility grant; a CLI posting
// events would be attributed to whatever launched it.
//
// Every entry point sleeps between events so apps see human-shaped input,
// so callers must run these off the cooperative pool (see `queue`).
//

import Foundation
import CoreGraphics
import Carbon.HIToolbox

enum InputError: Error, CustomStringConvertible {
    case offScreen(CGPoint)
    case badKeyCombo(String)
    case eventFailed(String)
    case focusLost(posted: Int)
    case receiptStale(posted: Int)

    var description: String {
        switch self {
        // Not Int(p.x): that traps on a huge or non-finite coordinate.
        case .offScreen(let p): return "Point (\(p.x.rounded()), \(p.y.rounded())) is outside every display"
        case .badKeyCombo(let s): return "Unknown key combo '\(s)'"
        case .eventFailed(let s): return "Could not create \(s) event"
        case .focusLost(let posted): return "the target window lost keyboard focus; stopped after \(posted) of the requested characters or presses"
        case .receiptStale(let posted): return "ERR_STALE_RECEIPT: observe receipt became stale during input synthesis; stopped after \(posted) step(s)"
        }
    }
}

enum MouseButton: String {
    case left, right, middle

    var down: CGEventType {
        switch self {
        case .left: return .leftMouseDown
        case .right: return .rightMouseDown
        case .middle: return .otherMouseDown
        }
    }

    var up: CGEventType {
        switch self {
        case .left: return .leftMouseUp
        case .right: return .rightMouseUp
        case .middle: return .otherMouseUp
        }
    }

    var dragged: CGEventType {
        switch self {
        case .left: return .leftMouseDragged
        case .right: return .rightMouseDragged
        case .middle: return .otherMouseDragged
        }
    }

    var cgButton: CGMouseButton {
        switch self {
        case .left: return .left
        case .right: return .right
        case .middle: return .center
        }
    }
}

/// A parsed key chord: modifier flags plus a virtual keycode.
struct KeyCombo: Equatable {
    let flags: CGEventFlags
    let keyCode: UInt32
}

/// Parse "cmd+shift+s", "cmd+shift-s", "ctrl-h", or a bare "enter".
///
/// BFD's parser splits on the last "-" only; agents overwhelmingly write
/// "cmd+s", so accept "+" as the separator too. A trailing "+" or "-" is the
/// key itself ("cmd++" is cmd and plus, "cmd+-" is cmd and minus).
func parseKeyCombo(_ spec: String) throws -> KeyCombo {
    let trimmed = spec.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { throw InputError.badKeyCombo(spec) }

    var parts: [String]
    if trimmed.count == 1 {
        parts = [trimmed]
    } else if trimmed.hasSuffix("+") || trimmed.hasSuffix("-") {
        let key = String(trimmed.last!)
        let head = String(trimmed.dropLast())
        // The separator before the key can be either character.
        let mods = head.dropLast()
        parts = mods.split(whereSeparator: { $0 == "+" || $0 == "-" }).map(String.init) + [key]
    } else {
        parts = trimmed.split(whereSeparator: { $0 == "+" || $0 == "-" }).map(String.init)
    }
    guard let keyPart = parts.popLast()?.lowercased() else { throw InputError.badKeyCombo(spec) }
    guard let keyCode = BFDKeycodes[keyPart] else { throw InputError.badKeyCombo(spec) }

    var flags = CGEventFlags()
    for mod in parts.map({ $0.lowercased() }) {
        switch mod {
        case "cmd", "command", "lcmd", "rcmd", "super", "meta": flags.insert(.maskCommand)
        case "alt", "opt", "option", "lalt", "ralt": flags.insert(.maskAlternate)
        case "ctrl", "control", "lctrl", "rctrl": flags.insert(.maskControl)
        case "shift", "lshift", "rshift": flags.insert(.maskShift)
        case "fn": flags.insert(.maskSecondaryFn)
        case "hyper": flags.formUnion([.maskCommand, .maskAlternate, .maskControl, .maskShift])
        case "meh": flags.formUnion([.maskAlternate, .maskControl, .maskShift])
        default: throw InputError.badKeyCombo(spec)
        }
    }
    return KeyCombo(flags: flags, keyCode: keyCode)
}

/// Parse a modifier list ("cmd+shift") into flags for mouse events.
func parseModifierFlags(_ spec: String?) throws -> CGEventFlags {
    guard let spec, !spec.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
    // Reuse the combo parser with a throwaway key.
    return try parseKeyCombo("\(spec)+a").flags
}

/// Protocol seam for input synthesis so RPC handlers can be tested without posting
/// real CGEvents to the host desktop.
protocol InputSynthesizing: AnyObject, Sendable {
    var queue: DispatchQueue { get }
    var displayFrames: [CGRect] { get set }
    func position() -> CGPoint
    func move(to point: CGPoint) throws
    func click(at point: CGPoint?, button: MouseButton, count: Int, flags: CGEventFlags, freshnessCheck: (() -> Bool)?) throws -> CGPoint
    func drag(from: CGPoint, to: CGPoint, button: MouseButton, steps: Int, flags: CGEventFlags, freshnessCheck: (() -> Bool)?) throws
    func scroll(at point: CGPoint?, dx: Int, dy: Int, flags: CGEventFlags, freshnessCheck: (() -> Bool)?) throws -> CGPoint
    func type(_ text: String, stillFocused: (() -> Bool)?, pid: pid_t?, freshnessCheck: (() -> Bool)?) throws
    func press(_ combo: KeyCombo, count: Int, stillFocused: (() -> Bool)?, pid: pid_t?, freshnessCheck: (() -> Bool)?) throws
}

final class InputSynthesizer: InputSynthesizing, @unchecked Sendable {
    static let shared = InputSynthesizer()

    /// Serial queue for synthesis. Handlers run on the cooperative pool and
    /// must not sleep there; hop here and complete from here.
    let queue = DispatchQueue(label: "com.thegrid.input", qos: .userInteractive)

    private let source = CGEventSource(stateID: .hidSystemState)
    private let eventPoster: ((CGEvent, pid_t?) -> Void)?
    private let sleepFn: ((TimeInterval) -> Void)?

    init(
        eventPoster: ((CGEvent, pid_t?) -> Void)? = nil,
        sleepFn: ((TimeInterval) -> Void)? = nil
    ) {
        self.eventPoster = eventPoster
        self.sleepFn = sleepFn
    }

    /// Stamped into every synthesized event's eventSourceUserData ("GRID") so
    /// an event tap can tell agent input from the user's.
    static let syntheticEventTag: Int64 = 0x4752_4944

    // Ceilings on caller-supplied repeats. The queue is serial and sleeps
    // between events, so an unbounded count would wedge all input for hours.
    static let maxRepeat = 100
    static let maxDragSteps = 500

    // Delays in seconds. Apps drop events that arrive with no gap.
    private let settle: TimeInterval = 0.02
    private let dragStepDelay: TimeInterval = 0.01

    /// Screen frames used for the bounds check; refreshed by callers with
    /// the state manager's display list before each request.
    var displayFrames: [CGRect] = []

    // MARK: - Query

    func position() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    // MARK: - Mouse

    func move(to point: CGPoint) throws {
        try checkOnScreen(point)
        try post(.mouseMoved, at: point, button: .left)
        sleep(settle)
    }

    func click(
        at point: CGPoint?,
        button: MouseButton = .left,
        count: Int = 1,
        flags: CGEventFlags = [],
        freshnessCheck: (() -> Bool)? = nil
    ) throws -> CGPoint {
        let target = point ?? position()
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        try move(to: target)
        let clicks = min(max(count, 1), Self.maxRepeat)
        for n in 1...clicks {
            if let freshnessCheck, !freshnessCheck() {
                throw InputError.receiptStale(posted: n - 1)
            }
            try post(button.down, at: target, button: button, clickState: n, flags: flags)
            sleep(settle)
            try post(button.up, at: target, button: button, clickState: n, flags: flags)
            if n < clicks { sleep(settle * 2) }
        }
        return target
    }

    /// Deterministically precompute every interpolated drag waypoint from `from`
    /// to `to` over `steps` steps (clamped to `1...maxDragSteps`).
    ///
    /// Always uses the exact supplied destination point `to` for the final step
    /// (never `from + (to - from) * 1.0`, which can round onto a redaction boundary
    /// or outside `sourceRectPt` in IEEE 754 floating-point arithmetic).
    static func dragWaypoints(from: CGPoint, to: CGPoint, steps: Int = 12) -> [CGPoint] {
        let n = min(max(steps, 1), Self.maxDragSteps)
        var waypoints: [CGPoint] = []
        waypoints.reserveCapacity(n)
        for i in 1...n {
            if i == n {
                waypoints.append(to)
            } else {
                let t = CGFloat(i) / CGFloat(n)
                waypoints.append(CGPoint(
                    x: from.x + (to.x - from.x) * t,
                    y: from.y + (to.y - from.y) * t
                ))
            }
        }
        return waypoints
    }

    func drag(
        from: CGPoint,
        to: CGPoint,
        button: MouseButton = .left,
        steps: Int = 12,
        flags: CGEventFlags = [],
        freshnessCheck: (() -> Bool)? = nil
    ) throws {
        let waypoints = Self.dragWaypoints(from: from, to: to, steps: steps)
        try checkOnScreen(from)
        try checkOnScreen(to)
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        try move(to: from)
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        try post(button.down, at: from, button: button, clickState: 1, flags: flags)
        var lastValidPoint = from
        sleep(settle * 3)
        for (index, p) in waypoints.enumerated() {
            if let freshnessCheck, !freshnessCheck() {
                // Button is currently held down: immediately post a matching mouseUp
                // release at the last valid point so the button is never left stuck down.
                try? post(button.up, at: lastValidPoint, button: button, clickState: 1, flags: flags)
                sleep(settle)
                throw InputError.receiptStale(posted: index)
            }
            try post(button.dragged, at: p, button: button, clickState: 1, flags: flags)
            lastValidPoint = p
            sleep(dragStepDelay)
        }
        sleep(settle * 3)
        if let freshnessCheck, !freshnessCheck() {
            try? post(button.up, at: lastValidPoint, button: button, clickState: 1, flags: flags)
            sleep(settle)
            throw InputError.receiptStale(posted: waypoints.count)
        }
        try post(button.up, at: to, button: button, clickState: 1, flags: flags)
        sleep(settle)
    }

    /// Build a scroll wheel CGEvent, explicitly setting `event.location = targetPoint`
    /// whenever a target point is supplied so cursor drift during the move-to-scroll
    /// settle interval cannot redirect the scroll event into a redacted region.
    func makeScrollEvent(
        at targetPoint: CGPoint?,
        dx: Int,
        dy: Int,
        flags: CGEventFlags = []
    ) throws -> CGEvent {
        guard let ev = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(clamping: dy),
            wheel2: Int32(clamping: dx),
            wheel3: 0
        ) else {
            throw InputError.eventFailed("scroll")
        }
        if let targetPoint {
            ev.location = targetPoint
        }
        ev.flags = flags
        return ev
    }

    /// Positive dy scrolls content up (wheel toward the user is negative),
    /// matching the sign CGEvent uses.
    func scroll(
        at point: CGPoint?,
        dx: Int,
        dy: Int,
        flags: CGEventFlags = [],
        freshnessCheck: (() -> Bool)? = nil
    ) throws -> CGPoint {
        let target = point ?? position()
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        try move(to: target)
        if let freshnessCheck, !freshnessCheck() {
            throw InputError.receiptStale(posted: 0)
        }
        let ev = try makeScrollEvent(at: target, dx: dx, dy: dy, flags: flags)
        send(ev)
        sleep(settle)
        return target
    }

    // MARK: - Keyboard

    /// Type literal text. Modifier flags are cleared so text never becomes a
    /// shortcut; use `press` for chords.
    /// `stillFocused` and `freshnessCheck` are asked before every chunk; once
    /// either says no, nothing further is posted and the error reports how much
    /// already went out.
    /// With `pid`, events are delivered straight to that process instead of
    /// to whichever app is frontmost when the window server dequeues them, so
    /// focus stolen by another app between the check and delivery cannot
    /// redirect a chunk.
    func type(
        _ text: String,
        stillFocused: (() -> Bool)? = nil,
        pid: pid_t? = nil,
        freshnessCheck: (() -> Bool)? = nil
    ) throws {
        let units = Array(text.utf16)
        // keyboardSetUnicodeString accepts at most 20 UTF-16 units per event. Guarded typing uses
        // 5: focus/freshness is checked before every chunk, and a window of the same app that
        // steals focus between the check and delivery can receive one chunk, so the chunk is the
        // size of the leak.
        let size = (stillFocused == nil && freshnessCheck == nil) ? 20 : 5
        var i = 0
        while i < units.count {
            if let freshnessCheck, !freshnessCheck() { throw InputError.receiptStale(posted: i) }
            if let stillFocused {
                if !stillFocused() { throw InputError.focusLost(posted: i) }
                // Revalidate freshness AFTER the synchronous cross-process AX focus query
                // and immediately before posting keyDown so a geometryRevision or activeSpaceID
                // change during stillFocused() fails closed with zero posted events for this chunk.
                if let freshnessCheck, !freshnessCheck() { throw InputError.receiptStale(posted: i) }
            }
            var end = min(i + size, units.count)
            // Never split a surrogate pair across two events.
            if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end += 1 }
            let chunk = Array(units[i..<end])
            for type in [CGEventType.keyDown, .keyUp] {
                guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: type == .keyDown) else {
                    throw InputError.eventFailed("key")
                }
                ev.flags = []
                chunk.withUnsafeBufferPointer { buf in
                    ev.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                }
                send(ev, pid: pid)
            }
            sleep(settle)
            i = end
        }
    }

    func press(
        _ combo: KeyCombo,
        count: Int = 1,
        stillFocused: (() -> Bool)? = nil,
        pid: pid_t? = nil,
        freshnessCheck: (() -> Bool)? = nil
    ) throws {
        for n in 0..<min(max(count, 1), Self.maxRepeat) {
            if let freshnessCheck, !freshnessCheck() { throw InputError.receiptStale(posted: n) }
            if let stillFocused {
                if !stillFocused() { throw InputError.focusLost(posted: n) }
                // Revalidate freshness AFTER the synchronous cross-process AX focus query
                // and immediately before posting keyDown so a geometryRevision or activeSpaceID
                // change during stillFocused() fails closed with zero posted events for this press.
                if let freshnessCheck, !freshnessCheck() { throw InputError.receiptStale(posted: n) }
            }
            for down in [true, false] {
                guard let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(combo.keyCode), keyDown: down) else {
                    throw InputError.eventFailed("key")
                }
                ev.flags = combo.flags
                send(ev, pid: pid)
                sleep(settle)
            }
        }
    }

    // MARK: - Helpers

    private func checkOnScreen(_ p: CGPoint) throws {
        // No display info yet (early startup): let it through.
        guard !displayFrames.isEmpty else { return }
        guard displayFrames.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(p) }) else {
            throw InputError.offScreen(p)
        }
    }

    private func post(_ type: CGEventType, at point: CGPoint, button: MouseButton,
                      clickState: Int = 0, flags: CGEventFlags = []) throws {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button.cgButton) else {
            throw InputError.eventFailed("mouse")
        }
        if clickState > 0 {
            ev.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        }
        if button == .middle {
            ev.setIntegerValueField(.mouseEventButtonNumber, value: 2)
        }
        ev.flags = flags
        send(ev)
    }

    /// When agent input was last posted. Input sent with postToPid can count in
    /// the HID keyDown counter without crossing the BFD tap, so the tap watchdog
    /// treats intervals that overlap it as inconclusive.
    private static let lastSendLock = NSLock()
    nonisolated(unsafe) private static var _lastSendAt = Date.distantPast
    static var lastSendAt: Date {
        lastSendLock.lock()
        defer { lastSendLock.unlock() }
        return _lastSendAt
    }

    private func send(_ ev: CGEvent, pid: pid_t? = nil) {
        Self.lastSendLock.lock()
        Self._lastSendAt = Date()
        Self.lastSendLock.unlock()
        ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        if let eventPoster {
            eventPoster(ev, pid)
        } else if let pid {
            ev.postToPid(pid)
        } else {
            ev.post(tap: .cghidEventTap)
        }
    }

    private func sleep(_ s: TimeInterval) {
        if let sleepFn {
            sleepFn(s)
        } else {
            Thread.sleep(forTimeInterval: s)
        }
    }
}
