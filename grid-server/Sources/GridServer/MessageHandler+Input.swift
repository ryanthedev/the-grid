//
// MessageHandler+Input.swift
// GridServer
//
// input.* RPC methods: synthesized mouse and keyboard input. Coordinates are
// global Quartz points (top-left origin), the same space `display.list` and
// window frames use.
//

import Foundation
import CoreGraphics
import ApplicationServices

extension MessageHandler {

    func registerInputHandlers() {
        register(method: "input.mouse.position") { [weak self] request, completion in
            let synth = self?.inputSynthesizer ?? InputSynthesizer.shared
            let p = synth.position()
            completion(Response(id: request.id, result: AnyCodable(["x": p.x, "y": p.y])))
        }

        register(method: "input.mouse.move") { [weak self] request, completion in
            guard let self else { return }
            let params = request.params
            let receipt: ObserveReceipt?
            let point: CGPoint
            do {
                receipt = try ObserveReceiptGuard.parseOptionalReceipt(from: params)
                guard let resolved = try ObserveReceiptGuard.resolvePoint(
                    params: params,
                    xKey: "x",
                    yKey: "y",
                    imageXKey: "imageX",
                    imageYKey: "imageY",
                    receipt: receipt,
                    required: true
                ) else {
                    completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "x and y are required")))
                    return
                }
                point = resolved
            } catch let err as ObserveReceiptError {
                self.rejectReceipt(request, err, completion)
                return
            } catch {
                completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "\(error)")))
                return
            }

            self.synthesize(request, completion, receipt: receipt, receiptTarget: .point(point)) { synth, _, _ in
                try synth.move(to: point)
                return ["x": point.x, "y": point.y]
            }
        }

        register(method: "input.mouse.click") { [weak self] request, completion in
            guard let self else { return }
            let params = request.params
            let receipt: ObserveReceipt?
            let point: CGPoint?
            do {
                receipt = try ObserveReceiptGuard.parseOptionalReceipt(from: params)
                point = try ObserveReceiptGuard.resolvePoint(
                    params: params,
                    xKey: "x",
                    yKey: "y",
                    imageXKey: "imageX",
                    imageYKey: "imageY",
                    receipt: receipt,
                    required: false
                )
            } catch let err as ObserveReceiptError {
                self.rejectReceipt(request, err, completion)
                return
            } catch {
                completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "\(error)")))
                return
            }

            let button = MouseButton(rawValue: Self.string(params, "button") ?? "left") ?? .left
            let count = Self.int(params, "count") ?? 1
            let modifiers = Self.string(params, "modifiers")
            let synth = self.inputSynthesizer
            // Pin click target before receipt validation when a receipt is supplied so cursor
            // position cannot drift into a redacted rect between validation and synthesis.
            let pinnedPoint: CGPoint? = receipt != nil ? (point ?? synth.position()) : point
            let receiptTarget: ObserveReceiptTarget = pinnedPoint.map { .point($0) } ?? .none

            self.synthesize(
                request,
                completion,
                focusing: Self.windowID(params),
                reaching: { pinnedPoint ?? synth.position() },
                receipt: receipt,
                receiptTarget: receiptTarget
            ) { synth, _, freshnessCheck in
                let flags = try parseModifierFlags(modifiers)
                let at = try synth.click(at: pinnedPoint, button: button, count: count, flags: flags, freshnessCheck: freshnessCheck)
                return ["x": at.x, "y": at.y, "button": button.rawValue, "count": count]
            }
        }

        register(method: "input.mouse.drag") { [weak self] request, completion in
            guard let self else { return }
            let params = request.params
            let receipt: ObserveReceipt?
            let from: CGPoint
            let to: CGPoint
            do {
                receipt = try ObserveReceiptGuard.parseOptionalReceipt(from: params)
                guard let resolvedFrom = try ObserveReceiptGuard.resolvePoint(
                    params: params,
                    xKey: "fromX",
                    yKey: "fromY",
                    imageXKey: "fromImageX",
                    imageYKey: "fromImageY",
                    receipt: receipt,
                    required: true
                ),
                let resolvedTo = try ObserveReceiptGuard.resolvePoint(
                    params: params,
                    xKey: "toX",
                    yKey: "toY",
                    imageXKey: "toImageX",
                    imageYKey: "toImageY",
                    receipt: receipt,
                    required: true
                ) else {
                    completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "fromX, fromY, toX, toY are required")))
                    return
                }
                from = resolvedFrom
                to = resolvedTo
            } catch let err as ObserveReceiptError {
                self.rejectReceipt(request, err, completion)
                return
            } catch {
                completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "\(error)")))
                return
            }

            let button = MouseButton(rawValue: Self.string(params, "button") ?? "left") ?? .left
            let steps = Self.int(params, "steps") ?? 12
            let modifiers = Self.string(params, "modifiers")
            let waypoints = receipt != nil ? InputSynthesizer.dragWaypoints(from: from, to: to, steps: steps) : []
            self.synthesize(
                request,
                completion,
                focusing: Self.windowID(params),
                reaching: { from },
                receipt: receipt,
                receiptTarget: .segment(from: from, to: to, waypoints: waypoints)
            ) { synth, _, freshnessCheck in
                let flags = try parseModifierFlags(modifiers)
                try synth.drag(from: from, to: to, button: button, steps: steps, flags: flags, freshnessCheck: freshnessCheck)
                return ["from": ["x": from.x, "y": from.y], "to": ["x": to.x, "y": to.y]]
            }
        }

        register(method: "input.mouse.scroll") { [weak self] request, completion in
            guard let self else { return }
            let params = request.params
            let receipt: ObserveReceipt?
            let point: CGPoint?
            do {
                receipt = try ObserveReceiptGuard.parseOptionalReceipt(from: params)
                point = try ObserveReceiptGuard.resolvePoint(
                    params: params,
                    xKey: "x",
                    yKey: "y",
                    imageXKey: "imageX",
                    imageYKey: "imageY",
                    receipt: receipt,
                    required: false
                )
            } catch let err as ObserveReceiptError {
                self.rejectReceipt(request, err, completion)
                return
            } catch {
                completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "\(error)")))
                return
            }

            let dx = Self.int(params, "dx") ?? 0
            let dy = Self.int(params, "dy") ?? 0
            let modifiers = Self.string(params, "modifiers")
            let synth = self.inputSynthesizer
            let pinnedPoint: CGPoint? = receipt != nil ? (point ?? synth.position()) : point
            let receiptTarget: ObserveReceiptTarget = pinnedPoint.map { .point($0) } ?? .none

            self.synthesize(
                request,
                completion,
                focusing: Self.windowID(params),
                reaching: { pinnedPoint ?? synth.position() },
                receipt: receipt,
                receiptTarget: receiptTarget
            ) { synth, _, freshnessCheck in
                let flags = try parseModifierFlags(modifiers)
                let at = try synth.scroll(at: pinnedPoint, dx: dx, dy: dy, flags: flags, freshnessCheck: freshnessCheck)
                return ["x": at.x, "y": at.y, "dx": dx, "dy": dy]
            }
        }

        register(method: "input.key.type") { [weak self] request, completion in
            guard let self else { return }
            let receipt: ObserveReceipt?
            do {
                receipt = try ObserveReceiptGuard.parseOptionalReceipt(from: request.params)
            } catch let err as ObserveReceiptError {
                self.rejectReceipt(request, err, completion)
                return
            } catch {
                completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "\(error)")))
                return
            }

            guard let text = Self.string(request.params, "text") else {
                completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "text is required")))
                return
            }
            let allowSecure = request.params?["allowSecure"]?.value as? Bool ?? false
            self.synthesize(
                request,
                completion,
                focusing: Self.windowID(request.params),
                receipt: receipt,
                receiptTarget: .none
            ) { synth, guarded, freshnessCheck in
                // A guarded call knows its target app, so it can see where the caret is.
                if let guarded, !allowSecure, UIAutomation.focusIsSecureField(pid: guarded.pid) {
                    throw UIError.secureField
                }
                try synth.type(text, stillFocused: guarded?.stillFocused, pid: guarded?.pid, freshnessCheck: freshnessCheck)
                return ["typed": text.count]
            }
        }

        register(method: "input.key.press") { [weak self] request, completion in
            guard let self else { return }
            let receipt: ObserveReceipt?
            do {
                receipt = try ObserveReceiptGuard.parseOptionalReceipt(from: request.params)
            } catch let err as ObserveReceiptError {
                self.rejectReceipt(request, err, completion)
                return
            } catch {
                completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "\(error)")))
                return
            }

            guard let spec = Self.string(request.params, "key") else {
                completion(Response(id: request.id, error: ErrorInfo(code: -32602, message: "key is required (e.g. 'cmd+s', 'enter')")))
                return
            }
            let count = Self.int(request.params, "count") ?? 1
            self.synthesize(
                request,
                completion,
                focusing: Self.windowID(request.params),
                receipt: receipt,
                receiptTarget: .none
            ) { synth, guarded, freshnessCheck in
                let combo = try parseKeyCombo(spec)
                try synth.press(combo, count: count, stillFocused: guarded?.stillFocused, pid: guarded?.pid, freshnessCheck: freshnessCheck)
                return ["key": spec, "count": count]
            }
        }
    }

    // MARK: - Helpers

    private func rejectReceipt(
        _ request: Request,
        _ error: ObserveReceiptError,
        _ completion: @escaping (Response) -> Void
    ) {
        JSONLogger.shared.log("input.receipt.reject", msg: error.description, data: [
            "method": request.method,
            "id": request.id,
            "code": error.rpcCode
        ])
        completion(Response(id: request.id, error: ErrorInfo(code: error.rpcCode, message: error.description)))
    }

    /// Validate optional ObserveReceipt (fail closed before focus or synthesis),
    /// refresh the on-screen bounds check, then run `work` on the input queue
    /// (it sleeps between events) and reply from there. With `focusing`, the
    /// window must verifiably hold keyboard focus or nothing is posted.
    private func synthesize(_ request: Request,
                            _ completion: @escaping (Response) -> Void,
                            focusing windowID: UInt32? = nil,
                            reaching point: (() -> CGPoint)? = nil,
                            receipt: ObserveReceipt? = nil,
                            receiptTarget: ObserveReceiptTarget = .none,
                            _ work: @escaping (_ synthesizer: any InputSynthesizing, _ guarded: KeyGuard?, _ freshnessCheck: (() -> Bool)?) throws -> [String: Any]) {
        let stateProvider = self.inputStateProvider
        let synthesizer = self.inputSynthesizer

        func refuse(_ reason: String, code: Int = -32000) {
            JSONLogger.shared.log("input.err", msg: reason, data: ["method": request.method, "id": request.id, "wid": windowID ?? 0, "code": code])
            completion(Response(id: request.id, error: ErrorInfo(code: code, message: reason)))
        }

        Task {
            // Fail closed on receipt staleness and redactions BEFORE focusing any window
            // or posting any synthesized input.
            if let receipt {
                let revBefore = self.geometryNotifier?.currentRevision
                let currentState = await stateProvider.getState()
                let revAfter = self.geometryNotifier?.currentRevision
                do {
                    guard let revBefore, let revAfter else {
                        throw ObserveReceiptError.staleReceipt(
                            "ERR_STALE_RECEIPT: current geometry revision is unavailable"
                        )
                    }
                    guard revBefore == revAfter else {
                        throw ObserveReceiptError.staleReceipt(
                            "ERR_STALE_RECEIPT: geometry revision changed during state read (\(revBefore) -> \(revAfter))"
                        )
                    }
                    if let freshnessProvider = stateProvider as? ObserveFreshnessProviding,
                       let notifier = self.geometryNotifier {
                        let (coherentRev, preSnapshot) = notifier.withCurrentRevision { currentRev in
                            (currentRev, freshnessProvider.currentFreshnessSnapshot())
                        }
                        guard coherentRev == revAfter else {
                            throw ObserveReceiptError.staleReceipt(
                                "ERR_STALE_RECEIPT: geometry revision changed during freshness read (\(revAfter) -> \(coherentRev))"
                            )
                        }
                        try ObserveReceiptGuard.validateFreshness(
                            receipt: receipt,
                            currentGeometryRevision: coherentRev,
                            snapshot: preSnapshot
                        )
                        try ObserveReceiptGuard.validateTargets(receipt: receipt, target: receiptTarget)
                    } else {
                        try ObserveReceiptGuard.validate(
                            receipt: receipt,
                            target: receiptTarget,
                            currentGeometryRevision: revAfter,
                            state: currentState
                        )
                    }
                } catch let err as ObserveReceiptError {
                    JSONLogger.shared.log("input.receipt.reject", msg: err.description, data: [
                        "method": request.method,
                        "id": request.id,
                        "code": err.rpcCode,
                        "receiptId": receipt.receiptId ?? "",
                        "geometryRevision": receipt.geometryRevision,
                        "displayUuid": receipt.displayUuid,
                        "spaceId": receipt.spaceId
                    ])
                    completion(Response(id: request.id, error: ErrorInfo(code: err.rpcCode, message: err.description)))
                    return
                } catch {
                    refuse("\(error)", code: ObserveReceiptErrorCode.invalidParams)
                    return
                }
            }

            var target: FocusTarget?
            if let windowID {
                let focusVerifier = self.inputFocusVerifier ?? Self.focusAndVerify
                switch await focusVerifier(windowID) {
                case .success(let verified): target = verified
                case .failure(let refusal):
                    refuse(refusal.reason)
                    return
                }
            }

            let postFocusRevBefore = (receipt != nil && windowID != nil) ? self.geometryNotifier?.currentRevision : nil
            let state = await stateProvider.getState()

            // Re-verify receipt freshness after focus acquisition to prevent TOCTOU drift.
            if let receipt, windowID != nil {
                let postFocusRevAfter = self.geometryNotifier?.currentRevision
                do {
                    guard let postFocusRevBefore, let postFocusRevAfter else {
                        throw ObserveReceiptError.staleReceipt(
                            "ERR_STALE_RECEIPT: current geometry revision is unavailable"
                        )
                    }
                    guard postFocusRevBefore == postFocusRevAfter else {
                        throw ObserveReceiptError.staleReceipt(
                            "ERR_STALE_RECEIPT: geometry revision changed during post-focus state read (\(postFocusRevBefore) -> \(postFocusRevAfter))"
                        )
                    }
                    if let freshnessProvider = stateProvider as? ObserveFreshnessProviding,
                       let notifier = self.geometryNotifier {
                        let (coherentRev, postSnapshot) = notifier.withCurrentRevision { currentRev in
                            (currentRev, freshnessProvider.currentFreshnessSnapshot())
                        }
                        guard coherentRev == postFocusRevAfter else {
                            throw ObserveReceiptError.staleReceipt(
                                "ERR_STALE_RECEIPT: geometry revision changed during post-focus freshness read (\(postFocusRevAfter) -> \(coherentRev))"
                            )
                        }
                        try ObserveReceiptGuard.validateFreshness(
                            receipt: receipt,
                            currentGeometryRevision: coherentRev,
                            snapshot: postSnapshot
                        )
                    } else {
                        try ObserveReceiptGuard.validateFreshness(
                            receipt: receipt,
                            currentGeometryRevision: postFocusRevAfter,
                            state: state
                        )
                    }
                } catch let err as ObserveReceiptError {
                    JSONLogger.shared.log("input.receipt.reject", msg: err.description, data: [
                        "method": request.method,
                        "id": request.id,
                        "code": err.rpcCode,
                        "phase": "post_focus"
                    ])
                    completion(Response(id: request.id, error: ErrorInfo(code: err.rpcCode, message: err.description)))
                    return
                } catch {
                    refuse("\(error)", code: ObserveReceiptErrorCode.staleReceipt)
                    return
                }
            }

            let frames = state.displays.compactMap { $0.frame }
            let liveGeometryNotifier = self.geometryNotifier
            let liveFreshnessProvider = self.inputFreshnessProvider
            let liveStillFocusedCheck = self.inputStillFocusedCheck
            // displayFrames is only ever touched on the input queue.
            synthesizer.queue.async {
                // Focus can move after the check above: during the queue hop, or while a
                // long string is going out. The synthesizer asks this before every chunk.
                let guarded: KeyGuard? = target.map { target in
                    KeyGuard(pid: target.pid) {
                        if let liveStillFocusedCheck {
                            return liveStillFocusedCheck(target)
                        }
                        return UIAutomation.checkFocus(pid: target.pid, window: target.window) == .held
                    }
                }
                // A pointer event goes to whatever is on top, not to the window the caller
                // was looking at; with a windowId the point must really reach that app.
                if let target, let point,
                   let covered = WindowHitTest.obstruction(at: point(), targetPid: target.pid, windowID: target.windowID,
                                                           in: WindowHitTest.onScreenWindows()) {
                    refuse(covered)
                    return
                }
                // Revalidate receipt freshness synchronously at the execution boundary
                // on the synthesis serial queue right before calling `work(synthesizer, guarded, freshnessCheck)`,
                // and pass the same synchronous revalidation closure into multi-event synthesis
                // (click/drag/scroll/type/press) so stale geometry/space changes halt execution mid-operation.
                // Captures (geometryRevision, ObserveFreshnessSnapshot) coherently under
                // `liveGeometryNotifier`'s revision lock for `ObserveFreshnessProviding`
                // (or uses a seqlock check `revBefore -> provider() -> revAfter` for custom
                // injected providers) so the synthesis queue never deadlocks and can never
                // observe a post-update display/space snapshot paired with an old revision.
                var activeDisplayFrames = frames
                let checkExecutionFreshness: (() throws -> ObserveFreshnessSnapshot)? = receipt.map { receipt in
                    {
                        let revBefore: Int?
                        let liveSnapshot: ObserveFreshnessSnapshot?
                        let revAfter: Int?
                        if let customProvider = liveFreshnessProvider {
                            revBefore = liveGeometryNotifier?.currentRevision
                            liveSnapshot = customProvider()
                            revAfter = liveGeometryNotifier?.currentRevision
                        } else if let provider = stateProvider as? ObserveFreshnessProviding,
                                  let notifier = liveGeometryNotifier {
                            let coherent = notifier.withCurrentRevision { currentRev in
                                (currentRev, provider.currentFreshnessSnapshot())
                            }
                            revBefore = coherent.0
                            liveSnapshot = coherent.1
                            revAfter = coherent.0
                        } else {
                            revBefore = liveGeometryNotifier?.currentRevision
                            liveSnapshot = (stateProvider as? ObserveFreshnessProviding)?.currentFreshnessSnapshot()
                            revAfter = liveGeometryNotifier?.currentRevision
                        }
                        guard let revBefore, let revAfter else {
                            throw ObserveReceiptError.staleReceipt(
                                "ERR_STALE_RECEIPT: current geometry revision is unavailable"
                            )
                        }
                        guard revBefore == revAfter else {
                            throw ObserveReceiptError.staleReceipt(
                                "ERR_STALE_RECEIPT: geometry revision changed during freshness snapshot read (\(revBefore) -> \(revAfter))"
                            )
                        }
                        guard let liveSnapshot else {
                            throw ObserveReceiptError.staleReceipt(
                                "ERR_STALE_RECEIPT: synchronous freshness snapshot is unavailable"
                            )
                        }
                        try ObserveReceiptGuard.validateFreshness(
                            receipt: receipt,
                            currentGeometryRevision: revAfter,
                            snapshot: liveSnapshot
                        )
                        return liveSnapshot
                    }
                }
                if let checkExecutionFreshness {
                    do {
                        let liveSnapshot = try checkExecutionFreshness()
                        activeDisplayFrames = liveSnapshot.displayFrames
                    } catch let err as ObserveReceiptError {
                        JSONLogger.shared.log("input.receipt.reject", msg: err.description, data: [
                            "method": request.method,
                            "id": request.id,
                            "code": err.rpcCode,
                            "phase": "execution_boundary"
                        ])
                        completion(Response(id: request.id, error: ErrorInfo(code: err.rpcCode, message: err.description)))
                        return
                    } catch {
                        refuse("\(error)", code: ObserveReceiptErrorCode.staleReceipt)
                        return
                    }
                }
                let midOpFreshnessCheck: (() -> Bool)? = checkExecutionFreshness.map { check in
                    { (try? check()) != nil }
                }
                synthesizer.displayFrames = activeDisplayFrames
                do {
                    let result = try work(synthesizer, guarded, midOpFreshnessCheck)
                    JSONLogger.shared.log("input.ok", data: ["method": request.method, "id": request.id])
                    completion(Response(id: request.id, result: AnyCodable(result)))
                } catch let err as ObserveReceiptError {
                    JSONLogger.shared.log("input.receipt.reject", msg: err.description, data: [
                        "method": request.method,
                        "id": request.id,
                        "code": err.rpcCode,
                        "phase": "mid_synthesis"
                    ])
                    completion(Response(id: request.id, error: ErrorInfo(code: err.rpcCode, message: err.description)))
                } catch let err as InputError {
                    if case .receiptStale = err {
                        JSONLogger.shared.log("input.receipt.reject", msg: err.description, data: [
                            "method": request.method,
                            "id": request.id,
                            "code": ObserveReceiptErrorCode.staleReceipt,
                            "phase": "mid_synthesis"
                        ])
                        completion(Response(id: request.id, error: ErrorInfo(code: ObserveReceiptErrorCode.staleReceipt, message: err.description)))
                    } else {
                        JSONLogger.shared.log("input.err", msg: "\(err)", data: ["method": request.method, "id": request.id])
                        completion(Response(id: request.id, error: ErrorInfo(code: -32000, message: "\(err)")))
                    }
                } catch {
                    JSONLogger.shared.log("input.err", msg: "\(error)", data: ["method": request.method, "id": request.id])
                    completion(Response(id: request.id, error: ErrorInfo(code: -32000, message: "\(error)")))
                }
            }
        }
    }

    /// What a guarded key call hands the synthesizer: the process to deliver
    /// to, and the focus check to repeat before every chunk.
    struct KeyGuard {
        let pid: pid_t
        let stillFocused: () -> Bool
    }

    struct FocusTarget: @unchecked Sendable {
        let windowID: UInt32
        let pid: pid_t
        let window: AXUIElement
    }

    struct FocusRefusal: Error {
        let reason: String
    }

    /// Focus `windowID`, then poll the OS until it really is the focused
    /// window. The grid's own focus cache is written optimistically by
    /// focusWindow, so it cannot be the check.
    static func focusAndVerify(_ windowID: UInt32) async -> Result<FocusTarget, FocusRefusal> {
        guard let context = await ManipulationContext.from(windowID: windowID) else {
            return .failure(FocusRefusal(reason: "window \(windowID) not found"))
        }
        guard context.pid != ProcessInfo.processInfo.processIdentifier else {
            return .failure(FocusRefusal(reason: "window \(windowID) belongs to the grid server; its focus cannot be verified"))
        }
        // Same preamble as window.focus: the intent mark stops the border sync loop.
        await EventRouter.shared.route(
            .commandFocusWindow(windowID: windowID, requestID: UUID().uuidString),
            from: .manual(reason: "cli")
        )
        await StateManager.shared.markCLIFocusIntent(windowID)
        let state = await StateManager.shared.getState()
        let manipulator = WindowManipulator(connectionID: state.metadata.connectionID)
        // The result is advisory: some apps (Calculator) reject AXRaise yet take
        // focus from the earlier steps. The OS check below is the verdict.
        let focusReported = await manipulator.focusWindow(context: context)
        var last = UIAutomation.FocusCheck.unknown("not checked")
        for _ in 0..<20 {
            let reading: (FocusTarget?, UIAutomation.FocusCheck) = await withCheckedContinuation { continuation in
                UIAutomation.shared.queue.async {
                    guard let window = manipulator.getAXElement(pid: context.pid, windowID: windowID) else {
                        continuation.resume(returning: (nil, .unknown("window is not reachable through accessibility")))
                        return
                    }
                    let target = FocusTarget(windowID: windowID, pid: context.pid, window: window)
                    continuation.resume(returning: (target, UIAutomation.checkFocus(pid: context.pid, window: window)))
                }
            }
            last = reading.1
            if let target = reading.0, last == .held { return .success(target) }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        let why: String
        switch last {
        case .held: why = "unknown"
        case .elsewhere(let what), .unknown(let what): why = what
        }
        let note = focusReported ? "" : "; the focus request itself reported failure"
        return .failure(FocusRefusal(reason: "window \(windowID) did not take keyboard focus (\(why)\(note)); nothing was posted"))
    }

    static func windowID(_ params: [String: AnyCodable]?, _ key: String = "windowId") -> UInt32? {
        number(params, key).flatMap { UInt32(exactly: $0) }
    }

    static func number(_ params: [String: AnyCodable]?, _ key: String) -> Double? {
        guard let v = params?[key]?.value else { return nil }
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let s = v as? String { return Double(s) }
        return nil
    }

    static func int(_ params: [String: AnyCodable]?, _ key: String) -> Int? {
        // Int(Double) traps on NaN and out-of-range values; a bad param must not take the server down.
        number(params, key).flatMap { Int(exactly: $0.rounded(.towardZero)) }
    }

    static func string(_ params: [String: AnyCodable]?, _ key: String) -> String? {
        params?[key]?.value as? String
    }
}
