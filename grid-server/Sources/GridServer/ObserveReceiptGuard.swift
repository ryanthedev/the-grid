//
// ObserveReceiptGuard.swift
// GridServer
//
// Validates optional ObserveReceipt payloads and translates image-space coordinates
// (Coordinate Rosetta Stone) on input.* RPCs before any input is synthesized.
//

import CoreGraphics
import Foundation

// MARK: - Error Codes & Types

enum ObserveReceiptErrorCode {
    static let invalidParams = -32602
    static let redactedTarget = -32002
    static let staleReceipt = -32003
}

enum ObserveReceiptError: Error, Equatable, CustomStringConvertible {
    case invalidReceipt(String)
    case invalidCoordinates(String)
    case staleReceipt(String)
    case redactedTarget(String)

    var rpcCode: Int {
        switch self {
        case .invalidReceipt, .invalidCoordinates:
            return ObserveReceiptErrorCode.invalidParams
        case .staleReceipt:
            return ObserveReceiptErrorCode.staleReceipt
        case .redactedTarget:
            return ObserveReceiptErrorCode.redactedTarget
        }
    }

    var description: String {
        switch self {
        case .invalidReceipt(let msg): return msg
        case .invalidCoordinates(let msg): return msg
        case .staleReceipt(let msg): return msg
        case .redactedTarget(let msg): return msg
        }
    }
}

// MARK: - Wire Schema Models

struct ObserveImageSize: Equatable, Sendable {
    let width: UInt32
    let height: UInt32
}

struct ObserveRedaction: Equatable, Sendable {
    let rectPt: CGRect
    let tier: String?
    let reason: String?
}

struct ObserveReceipt: Equatable, Sendable {
    let receiptId: String?
    let geometryRevision: UInt64
    let policyRevision: UInt64?
    let displayUuid: String
    let spaceId: UInt64
    let sourceRectPt: CGRect
    let imagePx: ObserveImageSize
    let scale: Double
    let redactions: [ObserveRedaction]
    let staleAfterMs: Double?
    let ptsNs: Int64

    /// Translate an image-space pixel coordinate into global Quartz display points
    /// through `sourceRectPt` and `imagePx` (Coordinate Rosetta Stone).
    /// Rejects non-finite values or coordinates outside `[0, width) x [0, height)`.
    func translateImagePoint(imageX: Double, imageY: Double) throws -> CGPoint {
        guard imageX.isFinite, imageY.isFinite else {
            throw ObserveReceiptError.invalidCoordinates("image coordinates must be finite")
        }
        let imageWidth = Double(imagePx.width)
        let imageHeight = Double(imagePx.height)
        guard imageX >= 0, imageX < imageWidth,
              imageY >= 0, imageY < imageHeight else {
            throw ObserveReceiptError.invalidCoordinates(
                "image coordinates (\(imageX), \(imageY)) out of bounds for [0, \(imagePx.width)) x [0, \(imagePx.height))"
            )
        }
        let globalX = Double(sourceRectPt.origin.x) + (imageX * Double(sourceRectPt.size.width)) / imageWidth
        let globalY = Double(sourceRectPt.origin.y) + (imageY * Double(sourceRectPt.size.height)) / imageHeight
        guard globalX.isFinite, globalY.isFinite else {
            throw ObserveReceiptError.invalidCoordinates("translated global coordinates are not finite")
        }
        return CGPoint(x: globalX, y: globalY)
    }
}

/// Target geometry checked against `receipt.redactions` and `receipt.sourceRectPt`.
enum ObserveReceiptTarget: Equatable, Sendable {
    case none
    case point(CGPoint)
    case segment(from: CGPoint, to: CGPoint, waypoints: [CGPoint] = [])
}

/// Per-display live freshness properties captured synchronously for ObserveReceipt
/// revalidation at both pre-dispatch and execution-boundary checkpoints.
struct ObserveDisplayFreshness: Equatable, Sendable {
    let activeSpaceID: UInt64?
    let frame: CGRect?
    let visibleFrame: CGRect?
    let backingScaleFactor: Double?

    init(
        activeSpaceID: UInt64?,
        frame: CGRect?,
        visibleFrame: CGRect? = nil,
        backingScaleFactor: Double?
    ) {
        self.activeSpaceID = activeSpaceID
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.backingScaleFactor = backingScaleFactor
    }
}

/// Synchronous, thread-safe snapshot of live display state (activeSpaceID, frame,
/// visibleFrame, backingScaleFactor) and its coherently published geometry revision,
/// used to revalidate ObserveReceipt freshness at the execution boundary on
/// `InputSynthesizer`'s serial queue without hopping onto an actor.
struct ObserveFreshnessSnapshot: Equatable, Sendable {
    /// Map of display UUID -> live display freshness state. Absence of a UUID means
    /// the display is not currently present.
    let displays: [String: ObserveDisplayFreshness]

    /// Geometry revision at which this display snapshot was published, when coupled
    /// to a `GridGeometryNotifier`.
    let geometryRevision: Int?

    /// Convenience view of display UUID -> active space ID (`nil` when the display
    /// exists but has no known active space ID).
    var activeSpaceByDisplay: [String: UInt64?] {
        displays.mapValues { $0.activeSpaceID }
    }

    /// Live display frames in this snapshot.
    var displayFrames: [CGRect] {
        displays.values.compactMap { $0.frame }
    }

    init(
        displays: [String: ObserveDisplayFreshness] = [:],
        geometryRevision: Int? = nil
    ) {
        self.displays = displays
        self.geometryRevision = geometryRevision
    }

    static func buildDisplays(from state: WindowManagerState) -> [String: ObserveDisplayFreshness] {
        var map: [String: ObserveDisplayFreshness] = [:]
        map.reserveCapacity(state.displays.count)
        for display in state.displays {
            map[display.uuid] = ObserveDisplayFreshness(
                activeSpaceID: ObserveReceiptGuard.resolveActiveSpaceID(for: display, in: state),
                frame: display.frame,
                visibleFrame: display.visibleFrame,
                backingScaleFactor: display.backingScaleFactor.map { Double($0) }
            )
        }
        return map
    }

    init(state: WindowManagerState, geometryRevision: Int? = nil) {
        self.displays = Self.buildDisplays(from: state)
        self.geometryRevision = geometryRevision
    }
}

/// Synchronous freshness snapshot provider safe to call from `InputSynthesizer.queue`.
/// Implementations must perform a pure lock-protected read and never call back into
/// `GridGeometryNotifier`.
protocol ObserveFreshnessProviding: AnyObject, Sendable {
    func currentFreshnessSnapshot() -> ObserveFreshnessSnapshot
}

/// Lock-protected store holding the latest `ObserveFreshnessSnapshot` for non-blocking
/// synchronous reads from the input synthesis queue.
final class ObserveFreshnessStore: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: ObserveFreshnessSnapshot
    private var _publishCount: Int = 0

    init(initial: ObserveFreshnessSnapshot = ObserveFreshnessSnapshot()) {
        self.latest = initial
    }

    func publish(_ snapshot: ObserveFreshnessSnapshot) {
        lock.withLock {
            latest = snapshot
            _publishCount += 1
        }
    }

    func update(from state: WindowManagerState, geometryRevision: Int? = nil) {
        let next = ObserveFreshnessSnapshot(state: state, geometryRevision: geometryRevision)
        publish(next)
    }

    func snapshot() -> ObserveFreshnessSnapshot {
        lock.withLock { latest }
    }

    var publishCount: Int {
        lock.withLock { _publishCount }
    }
}

// MARK: - Guard Implementation

enum ObserveReceiptGuard {

    // MARK: - Parsing

    /// Parse optional `receipt` from RPC params.
    /// Returns `nil` ONLY when `params` does NOT contain the `receipt` key
    /// (backwards-compatible human/CLI callers).
    /// Throws `.invalidReceipt` (-32602) when `receipt` is present with JSON `null`
    /// or any malformed value.
    static func parseOptionalReceipt(from params: [String: AnyCodable]?) throws -> ObserveReceipt? {
        guard let rawWrapped = params?["receipt"] else {
            return nil
        }
        let raw = unwrap(rawWrapped)
        if isNullValue(raw) {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: receipt must not be null")
        }
        guard let dict = asDictionary(raw) else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: expected object")
        }
        return try parseReceipt(from: dict)
    }

    /// Parse and validate an `ObserveReceipt` dictionary matching grid-studio's wire schema.
    static func parseReceipt(from dict: [String: Any]) throws -> ObserveReceipt {
        // receiptId / receiptID (optional non-empty string)
        let receiptId = try parseOptionalNonEmptyString(dict, keys: ["receiptId", "receiptID"], fieldName: "receiptId")

        // geometryRevision (required non-negative integer)
        guard let geometryRevision = try parseRequiredUInt64(dict, keys: ["geometryRevision"], fieldName: "geometryRevision") else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: geometryRevision is required")
        }

        // policyRevision (optional non-negative integer)
        let policyRevision = try parseOptionalUInt64(dict, keys: ["policyRevision"], fieldName: "policyRevision")

        // displayUuid / displayUUID (required non-empty string)
        guard let displayUuid = try parseOptionalNonEmptyString(dict, keys: ["displayUuid", "displayUUID"], fieldName: "displayUuid") else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: displayUuid is required")
        }

        // spaceId / spaceID (required positive UInt64; zero is rejected)
        guard let spaceId = try parseRequiredSpaceID(dict) else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: spaceId is required")
        }
        guard spaceId > 0 else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: spaceId must be > 0")
        }

        // sourceRectPt (required finite rect with positive width & height)
        guard let rawSourceRect = dict["sourceRectPt"] else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: sourceRectPt is required")
        }
        let sourceRectPt = try parseValidRect(rawSourceRect, fieldName: "sourceRectPt")

        // imagePx (required {width, height}, positive UInt32 pixel dimensions)
        guard let rawImagePx = dict["imagePx"] else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: imagePx is required")
        }
        let imagePx = try parseValidImageSize(rawImagePx, fieldName: "imagePx")

        // scale (required positive finite number; grid-studio always emits scale > 0)
        guard let rawScale = dict["scale"],
              !isNullValue(unwrap(rawScale)),
              let scale = extractFiniteDouble(rawScale),
              scale > 0 else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: scale is required and must be finite and > 0")
        }

        // redactions (optional array of {rectPt, tier, reason}; explicit null or non-array fails closed)
        let redactions = try parseRedactions(dict["redactions"])

        // staleAfterMs (optional finite number >= 0)
        let staleAfterMs: Double?
        if let rawStale = dict["staleAfterMs"], !isNullValue(unwrap(rawStale)) {
            guard let parsed = extractFiniteDouble(rawStale), parsed >= 0 else {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: staleAfterMs must be finite and >= 0")
            }
            staleAfterMs = parsed
        } else {
            staleAfterMs = nil
        }

        // ptsNs (required signed 64-bit integer matching grid-studio i64 wire type)
        guard let rawPtsNs = dict["ptsNs"],
              !isNullValue(unwrap(rawPtsNs)),
              let ptsNs = extractInt64(rawPtsNs) else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: ptsNs is required and must be a signed 64-bit integer")
        }

        return ObserveReceipt(
            receiptId: receiptId,
            geometryRevision: geometryRevision,
            policyRevision: policyRevision,
            displayUuid: displayUuid,
            spaceId: spaceId,
            sourceRectPt: sourceRectPt,
            imagePx: imagePx,
            scale: scale,
            redactions: redactions,
            staleAfterMs: staleAfterMs,
            ptsNs: ptsNs
        )
    }

    // MARK: - Coordinate Resolution

    /// Resolve a target point from either global point keys (`xKey`/`yKey`) or
    /// image-space keys (`imageXKey`/`imageYKey`) translated through `receipt`.
    static func resolvePoint(
        params: [String: AnyCodable]?,
        xKey: String,
        yKey: String,
        imageXKey: String,
        imageYKey: String,
        receipt: ObserveReceipt?,
        required: Bool
    ) throws -> CGPoint? {
        // When a receipt is present, explicitly supplied null values (NSNull / nil)
        // for any coordinate key must NEVER be treated as omitted (no cursor fallback).
        // Image-space coordinate keys are always strict regardless of receipt presence.
        let hasGlobalX = (receipt != nil) ? hasParamKey(params, xKey) : hasNonNullParam(params, xKey)
        let hasGlobalY = (receipt != nil) ? hasParamKey(params, yKey) : hasNonNullParam(params, yKey)
        let hasAnyGlobal = hasGlobalX || hasGlobalY

        let hasImageX = hasParamKey(params, imageXKey)
        let hasImageY = hasParamKey(params, imageYKey)
        let hasAnyImage = hasImageX || hasImageY

        if hasAnyGlobal && hasAnyImage {
            throw ObserveReceiptError.invalidCoordinates(
                "cannot specify both \(xKey)/\(yKey) and \(imageXKey)/\(imageYKey)"
            )
        }

        if hasAnyImage {
            guard hasImageX && hasImageY else {
                throw ObserveReceiptError.invalidCoordinates(
                    "both \(imageXKey) and \(imageYKey) must be provided together"
                )
            }
            guard let receipt else {
                throw ObserveReceiptError.invalidCoordinates(
                    "receipt is required when using \(imageXKey)/\(imageYKey)"
                )
            }
            guard let ix = extractFiniteParamDouble(params, imageXKey),
                  let iy = extractFiniteParamDouble(params, imageYKey) else {
                throw ObserveReceiptError.invalidCoordinates(
                    "\(imageXKey) and \(imageYKey) must be finite numbers"
                )
            }
            return try receipt.translateImagePoint(imageX: ix, imageY: iy)
        }

        if hasAnyGlobal {
            let parsedX: Double? = hasGlobalX ? extractFiniteParamDouble(params, xKey) : nil
            let parsedY: Double? = hasGlobalY ? extractFiniteParamDouble(params, yKey) : nil

            if hasGlobalX && parsedX == nil {
                throw ObserveReceiptError.invalidCoordinates(
                    "\(xKey) must be a finite number"
                )
            }
            if hasGlobalY && parsedY == nil {
                throw ObserveReceiptError.invalidCoordinates(
                    "\(yKey) must be a finite number"
                )
            }

            guard let x = parsedX, let y = parsedY else {
                // Preserve legacy receipt-free behavior on optional-point RPCs
                // (click/scroll): a partial (x-only or y-only) pair with a valid
                // finite value resolves to nil and falls back to the current cursor.
                if receipt == nil && !required {
                    return nil
                }
                throw ObserveReceiptError.invalidCoordinates(
                    "both \(xKey) and \(yKey) must be provided together"
                )
            }
            return CGPoint(x: x, y: y)
        }

        if required {
            throw ObserveReceiptError.invalidCoordinates(
                "\(xKey) and \(yKey) (or \(imageXKey) and \(imageYKey) with receipt) are required"
            )
        }
        return nil
    }

    // MARK: - Freshness & Redaction Validation

    /// Validate receipt freshness against live server state and geometry revision,
    /// then validate that no target point or drag segment hits any redaction rect.
    static func validate(
        receipt: ObserveReceipt,
        target: ObserveReceiptTarget,
        currentGeometryRevision: Int?,
        state: WindowManagerState
    ) throws {
        try validateFreshness(
            receipt: receipt,
            currentGeometryRevision: currentGeometryRevision,
            state: state
        )
        try validateTargets(receipt: receipt, target: target)
    }

    /// Verify `receipt.geometryRevision` matches the current geometry revision and
    /// `receipt.displayUuid` exists with `activeSpaceID == receipt.spaceId`.
    static func validateFreshness(
        receipt: ObserveReceipt,
        currentGeometryRevision: Int?,
        state: WindowManagerState
    ) throws {
        try validateFreshness(
            receipt: receipt,
            currentGeometryRevision: currentGeometryRevision,
            snapshot: ObserveFreshnessSnapshot(state: state)
        )
    }

    /// Synchronous freshness check against a thread-safe `ObserveFreshnessSnapshot`.
    static func validateFreshness(
        receipt: ObserveReceipt,
        currentGeometryRevision: Int?,
        snapshot: ObserveFreshnessSnapshot
    ) throws {
        guard let currentGeometryRevision, currentGeometryRevision >= 0 else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: current geometry revision is unavailable"
            )
        }
        if let snapshotRevision = snapshot.geometryRevision, snapshotRevision > currentGeometryRevision {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: freshness snapshot revision \(snapshotRevision) is ahead of current revision \(currentGeometryRevision)"
            )
        }
        guard receipt.geometryRevision == UInt64(currentGeometryRevision) else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: receipt geometryRevision \(receipt.geometryRevision) != current \(currentGeometryRevision)"
            )
        }

        guard let display = snapshot.displays[receipt.displayUuid] else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: display \(receipt.displayUuid) not found"
            )
        }

        guard let activeSpaceID = display.activeSpaceID, activeSpaceID == receipt.spaceId else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: display \(receipt.displayUuid) activeSpaceID \(display.activeSpaceID ?? 0) != receipt spaceId \(receipt.spaceId)"
            )
        }

        // Catch display resolution or arrangement changes immediately, even before
        // GridReconciler's 300ms debounced geometry revision bump completes.
        guard let liveFrame = display.frame,
              rect(liveFrame, contains: receipt.sourceRectPt) else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: display \(receipt.displayUuid) live frame \(String(describing: display.frame)) does not contain receipt sourceRectPt \(receipt.sourceRectPt)"
            )
        }

        // Catch backing scale changes immediately.
        guard let liveScale = display.backingScaleFactor,
              liveScale.isFinite,
              liveScale > 0,
              abs(liveScale - receipt.scale) <= 1e-6 else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: display \(receipt.displayUuid) backingScaleFactor \(String(describing: display.backingScaleFactor)) != receipt scale \(receipt.scale)"
            )
        }
    }

    /// Check that all receipt-backed target points lie inside `receipt.sourceRectPt`
    /// and that no target point or drag segment hits any redaction rect.
    static func validateTargets(
        receipt: ObserveReceipt,
        target: ObserveReceiptTarget
    ) throws {
        switch target {
        case .none:
            return
        case .point(let p):
            guard p.x.isFinite, p.y.isFinite else {
                throw ObserveReceiptError.invalidCoordinates("target coordinates must be finite")
            }
            guard halfOpenRect(receipt.sourceRectPt, contains: p) else {
                throw ObserveReceiptError.invalidCoordinates(
                    "target point (\(p.x), \(p.y)) is outside receipt sourceRectPt \(receipt.sourceRectPt)"
                )
            }
            for redaction in receipt.redactions {
                if rect(redaction.rectPt, contains: p) {
                    let detail = redaction.reason ?? redaction.tier ?? "redacted"
                    throw ObserveReceiptError.redactedTarget(
                        "ERR_REDACTED_TARGET: point (\(p.x), \(p.y)) hits redacted region (\(detail))"
                    )
                }
            }
        case .segment(let from, let to, let waypoints):
            guard from.x.isFinite, from.y.isFinite, to.x.isFinite, to.y.isFinite else {
                throw ObserveReceiptError.invalidCoordinates("drag coordinates must be finite")
            }
            guard halfOpenRect(receipt.sourceRectPt, contains: from) else {
                throw ObserveReceiptError.invalidCoordinates(
                    "drag start point (\(from.x), \(from.y)) is outside receipt sourceRectPt \(receipt.sourceRectPt)"
                )
            }
            guard halfOpenRect(receipt.sourceRectPt, contains: to) else {
                throw ObserveReceiptError.invalidCoordinates(
                    "drag end point (\(to.x), \(to.y)) is outside receipt sourceRectPt \(receipt.sourceRectPt)"
                )
            }
            for (index, waypoint) in waypoints.enumerated() {
                guard waypoint.x.isFinite, waypoint.y.isFinite else {
                    throw ObserveReceiptError.invalidCoordinates(
                        "drag waypoint[\(index)] coordinates must be finite"
                    )
                }
                guard halfOpenRect(receipt.sourceRectPt, contains: waypoint) else {
                    throw ObserveReceiptError.invalidCoordinates(
                        "drag waypoint[\(index)] (\(waypoint.x), \(waypoint.y)) is outside receipt sourceRectPt \(receipt.sourceRectPt)"
                    )
                }
            }
            for redaction in receipt.redactions {
                if rect(redaction.rectPt, contains: from)
                    || rect(redaction.rectPt, contains: to)
                    || segment(from: from, to: to, intersects: redaction.rectPt) {
                    let detail = redaction.reason ?? redaction.tier ?? "redacted"
                    throw ObserveReceiptError.redactedTarget(
                        "ERR_REDACTED_TARGET: drag segment (\(from.x), \(from.y))->(\(to.x), \(to.y)) intersects redacted region (\(detail))"
                    )
                }
                var prev = from
                for (index, waypoint) in waypoints.enumerated() {
                    if rect(redaction.rectPt, contains: waypoint)
                        || segment(from: prev, to: waypoint, intersects: redaction.rectPt) {
                        let detail = redaction.reason ?? redaction.tier ?? "redacted"
                        throw ObserveReceiptError.redactedTarget(
                            "ERR_REDACTED_TARGET: drag waypoint[\(index)] (\(waypoint.x), \(waypoint.y)) intersects redacted region (\(detail))"
                        )
                    }
                    prev = waypoint
                }
            }
        }
    }

    // MARK: - Geometry Math (Exact Conservative Closed-AABB vs Segment Intersection)

    /// Half-open containment check `[minX, maxX) x [minY, maxY)` matching Quartz
    /// display bounds and `[0, imagePx.width) x [0, imagePx.height)` semantics.
    /// Used for `receipt.sourceRectPt` so targets on an adjacent display's shared
    /// border (`x == maxX` or `y == maxY`) fail closed.
    static func halfOpenRect(_ rect: CGRect, contains point: CGPoint) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0,
              point.x.isFinite, point.y.isFinite else {
            return false
        }
        let minX = Double(rect.origin.x)
        let maxX = Double(rect.origin.x + rect.size.width)
        let minY = Double(rect.origin.y)
        let maxY = Double(rect.origin.y + rect.size.height)
        guard maxX.isFinite, maxY.isFinite else { return false }
        let px = Double(point.x)
        let py = Double(point.y)
        return px >= minX && px < maxX && py >= minY && py < maxY
    }

    /// Fail-closed closed-interval containment check `[minX, maxX] x [minY, maxY]`.
    static func rect(_ rect: CGRect, contains point: CGPoint) -> Bool {
        guard rect.size.width > 0, rect.size.height > 0 else { return false }
        let minX = Double(rect.origin.x)
        let maxX = Double(rect.origin.x + rect.size.width)
        let minY = Double(rect.origin.y)
        let maxY = Double(rect.origin.y + rect.size.height)
        let px = Double(point.x)
        let py = Double(point.y)
        return px >= minX && px <= maxX && py >= minY && py <= maxY
    }

    /// Fail-closed closed-interval rect containment check (`inner` fully inside `outer`).
    static func rect(_ outer: CGRect, contains inner: CGRect) -> Bool {
        guard outer.origin.x.isFinite, outer.origin.y.isFinite,
              outer.size.width.isFinite, outer.size.height.isFinite,
              outer.size.width > 0, outer.size.height > 0,
              inner.origin.x.isFinite, inner.origin.y.isFinite,
              inner.size.width.isFinite, inner.size.height.isFinite,
              inner.size.width > 0, inner.size.height > 0 else {
            return false
        }
        let outerMinX = Double(outer.origin.x)
        let outerMaxX = Double(outer.origin.x + outer.size.width)
        let outerMinY = Double(outer.origin.y)
        let outerMaxY = Double(outer.origin.y + outer.size.height)

        let innerMinX = Double(inner.origin.x)
        let innerMaxX = Double(inner.origin.x + inner.size.width)
        let innerMinY = Double(inner.origin.y)
        let innerMaxY = Double(inner.origin.y + inner.size.height)

        guard outerMaxX.isFinite, outerMaxY.isFinite,
              innerMaxX.isFinite, innerMaxY.isFinite else {
            return false
        }

        return innerMinX >= outerMinX
            && innerMinY >= outerMinY
            && innerMaxX <= outerMaxX
            && innerMaxY <= outerMaxY
    }

    /// Exact conservative closed-rectangle vs closed-segment intersection without
    /// reciprocal multiplication (`1.0 / dx`).
    ///
    /// By the 2D Separating Axis Theorem for a segment `AB` and a closed AABB `R`:
    /// 1. If either endpoint is contained in `R`, they intersect.
    /// 2. If `AABB(AB)` does not overlap `R` on X or Y (exact comparisons), they are disjoint.
    /// 3. Otherwise `AB` intersects `R` iff the 4 corners of `R` are NOT all strictly on
    ///    the same side of line `AB`, tested with exact error-free 2D orientation (`orientSign`).
    ///    Any corner with `orientSign == 0` (corner-touching / collinear) or non-finite
    ///    overflow fails closed and returns `true`.
    static func segment(from a: CGPoint, to b: CGPoint, intersects rect: CGRect) -> Bool {
        guard rect.size.width > 0, rect.size.height > 0 else { return false }

        if Self.rect(rect, contains: a) || Self.rect(rect, contains: b) {
            return true
        }

        let minX = Double(rect.origin.x)
        let maxX = Double(rect.origin.x + rect.size.width)
        let minY = Double(rect.origin.y)
        let maxY = Double(rect.origin.y + rect.size.height)

        let ax = Double(a.x)
        let ay = Double(a.y)
        let bx = Double(b.x)
        let by = Double(b.y)

        if max(ax, bx) < minX || min(ax, bx) > maxX || max(ay, by) < minY || min(ay, by) > maxY {
            return false
        }

        let corners: [(Double, Double)] = [
            (minX, minY),
            (maxX, minY),
            (maxX, maxY),
            (minX, maxY)
        ]

        var hasPositive = false
        var hasNegative = false
        for (cx, cy) in corners {
            guard let sign = exactOrientSign(ax: ax, ay: ay, bx: bx, by: by, cx: cx, cy: cy) else {
                // Fail closed on any non-finite overflow.
                return true
            }
            if sign == 0 {
                // Line passes through a corner while AABB(AB) overlaps R -> closed intersection.
                return true
            } else if sign > 0 {
                hasPositive = true
            } else {
                hasNegative = true
            }
            if hasPositive && hasNegative {
                return true
            }
        }

        return false
    }

    // MARK: - Exact 2D Orientation (Error-Free Transformations)

    /// Exact sign of `(bx - ax) * (cy - ay) - (by - ay) * (cx - ax)` using
    /// Shewchuk error-free transformations (`twoDiff`, FMA `twoProd`, `growExpansion`).
    /// Returns `-1`, `0`, `+1`, or `nil` if any intermediate value overflows to non-finite.
    private static func exactOrientSign(
        ax: Double, ay: Double,
        bx: Double, by: Double,
        cx: Double, cy: Double
    ) -> Int? {
        let (adxHi, adxLo) = twoDiff(bx, ax)
        let (bdyHi, bdyLo) = twoDiff(cy, ay)
        let (adyHi, adyLo) = twoDiff(by, ay)
        let (bdxHi, bdxLo) = twoDiff(cx, ax)

        let pairs: [(Double, Double)] = [
            twoProd(adxHi, bdyHi),
            twoProd(adxHi, bdyLo),
            twoProd(adxLo, bdyHi),
            twoProd(adxLo, bdyLo),
            twoProd(-adyHi, bdxHi),
            twoProd(-adyHi, bdxLo),
            twoProd(-adyLo, bdxHi),
            twoProd(-adyLo, bdxLo)
        ]

        var expansion: [Double] = []
        expansion.reserveCapacity(16)
        for (hi, lo) in pairs {
            guard hi.isFinite, lo.isFinite else { return nil }
            if lo != 0 {
                expansion = growExpansion(expansion, adding: lo)
            }
            if hi != 0 {
                expansion = growExpansion(expansion, adding: hi)
            }
        }

        for component in expansion.reversed() {
            guard component.isFinite else { return nil }
            if component > 0 { return 1 }
            if component < 0 { return -1 }
        }
        return 0
    }

    private static func twoSum(_ a: Double, _ b: Double) -> (hi: Double, lo: Double) {
        let x = a + b
        let bVirt = x - a
        let aVirt = x - bVirt
        let bRoundoff = b - bVirt
        let aRoundoff = a - aVirt
        return (x, aRoundoff + bRoundoff)
    }

    private static func twoDiff(_ a: Double, _ b: Double) -> (hi: Double, lo: Double) {
        let x = a - b
        let bVirt = a - x
        let aVirt = x + bVirt
        let bRoundoff = bVirt - b
        let aRoundoff = a - aVirt
        return (x, aRoundoff + bRoundoff)
    }

    private static func twoProd(_ a: Double, _ b: Double) -> (hi: Double, lo: Double) {
        let x = a * b
        let y = (-x).addingProduct(a, b)
        return (x, y)
    }

    private static func growExpansion(_ e: [Double], adding b: Double) -> [Double] {
        var q = b
        var out: [Double] = []
        out.reserveCapacity(e.count + 1)
        for component in e {
            let (newQ, h) = twoSum(q, component)
            q = newQ
            if h != 0 {
                out.append(h)
            }
        }
        if q != 0 || out.isEmpty {
            out.append(q)
        }
        return out
    }

    // MARK: - Private Helpers

    /// Resolve the live active space ID for a display.
    /// Fails closed (returns `nil`) when `display.currentSpaceID == 0` (e.g. during a
    /// macOS Space transition) rather than falling back to cached `SpaceState.isActive`.
    static func resolveActiveSpaceID(for display: DisplayState, in _: WindowManagerState) -> UInt64? {
        display.currentSpaceID != 0 ? display.currentSpaceID : nil
    }

    private static func parseValidRect(_ raw: Any, fieldName: String) throws -> CGRect {
        guard let dict = asDictionary(unwrap(raw)) else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: \(fieldName) must be an object")
        }
        guard let x = extractFiniteDouble(dict["x"]),
              let y = extractFiniteDouble(dict["y"]),
              let width = extractFiniteDouble(dict["width"]),
              let height = extractFiniteDouble(dict["height"]) else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: \(fieldName) must have finite x, y, width, height")
        }
        guard width > 0, height > 0 else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: \(fieldName) width and height must be > 0")
        }
        guard (x + width).isFinite, (y + height).isFinite else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: \(fieldName) bounds overflow")
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func parseValidImageSize(_ raw: Any, fieldName: String) throws -> ObserveImageSize {
        guard let dict = asDictionary(unwrap(raw)) else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: \(fieldName) must be an object")
        }
        guard let rawWidth = dict["width"],
              let rawHeight = dict["height"],
              let width = extractUInt32(rawWidth),
              let height = extractUInt32(rawHeight),
              width > 0, height > 0 else {
            throw ObserveReceiptError.invalidReceipt(
                "invalid receipt: \(fieldName) width and height must be positive UInt32 integers (1...\(UInt32.max))"
            )
        }
        return ObserveImageSize(width: width, height: height)
    }

    private static func parseRedactions(_ raw: Any?) throws -> [ObserveRedaction] {
        // Only default to [] when the 'redactions' key is absent from the receipt object.
        guard let raw else { return [] }
        let unwrapped = unwrap(raw)
        if isNullValue(unwrapped) {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: redactions must be an array, not null")
        }
        guard let items = unwrapped as? [Any] else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: redactions must be an array")
        }
        var result: [ObserveRedaction] = []
        result.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            guard let dict = asDictionary(unwrap(item)) else {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: redactions[\(index)] must be an object")
            }
            guard let rawRect = dict["rectPt"] else {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: redactions[\(index)].rectPt is required")
            }
            let rectPt = try parseValidRect(rawRect, fieldName: "redactions[\(index)].rectPt")

            let tier: String?
            if let rawTier = dict["tier"], !isNullValue(unwrap(rawTier)) {
                guard let s = unwrap(rawTier) as? String else {
                    throw ObserveReceiptError.invalidReceipt("invalid receipt: redactions[\(index)].tier must be a string")
                }
                tier = s
            } else {
                tier = nil
            }

            let reason: String?
            if let rawReason = dict["reason"], !isNullValue(unwrap(rawReason)) {
                guard let s = unwrap(rawReason) as? String else {
                    throw ObserveReceiptError.invalidReceipt("invalid receipt: redactions[\(index)].reason must be a string")
                }
                reason = s
            } else {
                reason = nil
            }

            result.append(ObserveRedaction(rectPt: rectPt, tier: tier, reason: reason))
        }
        return result
    }

    private static func parseOptionalNonEmptyString(
        _ dict: [String: Any],
        keys: [String],
        fieldName: String
    ) throws -> String? {
        var resolved: String?
        for key in keys {
            guard let raw = dict[key] else { continue }
            let unwrapped = unwrap(raw)
            if isNullValue(unwrapped) { continue }
            guard let s = unwrapped as? String, !s.isEmpty else {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: \(fieldName) must be a non-empty string")
            }
            if let existing = resolved, existing != s {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: conflicting \(fieldName) values")
            }
            resolved = s
        }
        return resolved
    }

    private static func parseRequiredUInt64(
        _ dict: [String: Any],
        keys: [String],
        fieldName: String
    ) throws -> UInt64? {
        var resolved: UInt64?
        for key in keys {
            guard let raw = dict[key] else { continue }
            let unwrapped = unwrap(raw)
            if isNullValue(unwrapped) { continue }
            guard let value = extractUInt64(unwrapped) else {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: \(fieldName) must be a non-negative integer")
            }
            if let existing = resolved, existing != value {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: conflicting \(fieldName) values")
            }
            resolved = value
        }
        return resolved
    }

    private static func parseOptionalUInt64(
        _ dict: [String: Any],
        keys: [String],
        fieldName: String
    ) throws -> UInt64? {
        return try parseRequiredUInt64(dict, keys: keys, fieldName: fieldName)
    }

    private static func parseRequiredSpaceID(_ dict: [String: Any]) throws -> UInt64? {
        var resolved: UInt64?
        for key in ["spaceId", "spaceID"] {
            guard let raw = dict[key] else { continue }
            let unwrapped = unwrap(raw)
            if isNullValue(unwrapped) { continue }
            let parsed: UInt64?
            if let s = unwrapped as? String {
                parsed = UInt64(s)
            } else {
                parsed = extractUInt64(unwrapped)
            }
            guard let value = parsed else {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: spaceId must be a positive integer")
            }
            if let existing = resolved, existing != value {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: conflicting spaceId/spaceID values")
            }
            resolved = value
        }
        return resolved
    }

    private static func hasParamKey(_ params: [String: AnyCodable]?, _ key: String) -> Bool {
        params?[key] != nil
    }

    private static func hasNonNullParam(_ params: [String: AnyCodable]?, _ key: String) -> Bool {
        guard let wrapped = params?[key] else { return false }
        return !isNullValue(unwrap(wrapped))
    }

    private static func extractFiniteParamDouble(_ params: [String: AnyCodable]?, _ key: String) -> Double? {
        guard let wrapped = params?[key] else { return nil }
        let v = unwrap(wrapped)
        if isNullValue(v) { return nil }
        if let d = extractFiniteDouble(v) {
            return d
        }
        if let s = v as? String, let d = Double(s), d.isFinite {
            return d
        }
        return nil
    }

    private static func unwrap(_ value: Any) -> Any {
        if let anyCodable = value as? AnyCodable {
            return anyCodable.value
        }
        return value
    }

    private static func isNullValue(_ value: Any) -> Bool {
        if value is NSNull { return true }
        let mirror = Mirror(reflecting: value)
        return mirror.displayStyle == .optional && mirror.children.isEmpty
    }

    private static func asDictionary(_ value: Any) -> [String: Any]? {
        if let dict = value as? [String: Any] {
            return dict
        }
        if let dict = value as? [String: AnyCodable] {
            return dict.mapValues { $0.value }
        }
        return nil
    }

    private static func extractFiniteDouble(_ raw: Any?) -> Double? {
        guard let raw else { return nil }
        let value = unwrap(raw)
        if value is Bool { return nil }
        if let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return nil
        }
        let d: Double?
        switch value {
        case let v as Double: d = v
        case let v as CGFloat: d = Double(v)
        case let v as Float: d = Double(v)
        case let v as Int: d = Double(v)
        case let v as Int64: d = Double(v)
        case let v as Int32: d = Double(v)
        case let v as UInt: d = Double(v)
        case let v as UInt64: d = Double(v)
        case let v as UInt32: d = Double(v)
        case let v as NSNumber: d = v.doubleValue
        default: d = nil
        }
        guard let d, d.isFinite else { return nil }
        return d
    }

    private static func extractUInt32(_ raw: Any) -> UInt32? {
        let value = unwrap(raw)
        if isNullValue(value) || value is Bool { return nil }
        if let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return nil
        }
        switch value {
        case let v as UInt32: return v
        case let v as UInt64: return UInt32(exactly: v)
        case let v as UInt: return UInt32(exactly: v)
        case let v as Int: return UInt32(exactly: v)
        case let v as Int64: return UInt32(exactly: v)
        case let v as Int32: return UInt32(exactly: v)
        case let v as Double:
            guard v.isFinite else { return nil }
            return UInt32(exactly: v)
        case let v as Float:
            guard v.isFinite else { return nil }
            return UInt32(exactly: Double(v))
        case let v as CGFloat:
            guard v.isFinite else { return nil }
            return UInt32(exactly: Double(v))
        case let v as NSNumber:
            if !CFNumberIsFloatType(v) {
                if String(cString: v.objCType) == "Q" {
                    return UInt32(exactly: v.uint64Value)
                }
                return UInt32(exactly: v.int64Value)
            }
            let d = v.doubleValue
            guard d.isFinite else { return nil }
            return UInt32(exactly: d)
        default:
            return nil
        }
    }

    private static func extractInt64(_ raw: Any) -> Int64? {
        let value = unwrap(raw)
        if isNullValue(value) || value is Bool { return nil }
        if let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return nil
        }
        switch value {
        case let v as Int64: return v
        case let v as Int: return Int64(exactly: v)
        case let v as Int32: return Int64(v)
        case let v as UInt64: return Int64(exactly: v)
        case let v as UInt: return Int64(exactly: v)
        case let v as UInt32: return Int64(v)
        case let v as Double:
            guard v.isFinite else { return nil }
            return Int64(exactly: v)
        case let v as Float:
            guard v.isFinite else { return nil }
            return Int64(exactly: Double(v))
        case let v as CGFloat:
            guard v.isFinite else { return nil }
            return Int64(exactly: Double(v))
        case let v as NSNumber:
            if !CFNumberIsFloatType(v) {
                if String(cString: v.objCType) == "Q" {
                    return Int64(exactly: v.uint64Value)
                }
                return v.int64Value
            }
            let d = v.doubleValue
            guard d.isFinite else { return nil }
            return Int64(exactly: d)
        default:
            return nil
        }
    }

    private static func extractUInt64(_ raw: Any) -> UInt64? {
        let value = unwrap(raw)
        if value is Bool { return nil }
        if let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return nil
        }
        switch value {
        case let v as UInt64: return v
        case let v as UInt: return UInt64(v)
        case let v as UInt32: return UInt64(v)
        case let v as Int: return v >= 0 ? UInt64(v) : nil
        case let v as Int64: return v >= 0 ? UInt64(v) : nil
        case let v as Int32: return v >= 0 ? UInt64(v) : nil
        case let v as Double:
            guard v.isFinite, v >= 0, v.rounded(.towardZero) == v, v < Double(UInt64.max) else { return nil }
            return UInt64(v)
        case let v as NSNumber:
            if !CFNumberIsFloatType(v) {
                if String(cString: v.objCType) == "Q" {
                    return v.uint64Value
                }
                let signed = v.int64Value
                return signed >= 0 ? UInt64(signed) : nil
            }
            let d = v.doubleValue
            guard d.isFinite, d >= 0, d.rounded(.towardZero) == d, d < Double(UInt64.max) else { return nil }
            return UInt64(d)
        default:
            return nil
        }
    }
}
