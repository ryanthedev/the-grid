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
    let width: Double
    let height: Double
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
    let scale: Double?
    let redactions: [ObserveRedaction]
    let staleAfterMs: Double?
    let ptsNs: UInt64?

    /// Translate an image-space pixel coordinate into global Quartz display points
    /// through `sourceRectPt` and `imagePx` (Coordinate Rosetta Stone).
    /// Rejects non-finite values or coordinates outside `[0, width) x [0, height)`.
    func translateImagePoint(imageX: Double, imageY: Double) throws -> CGPoint {
        guard imageX.isFinite, imageY.isFinite else {
            throw ObserveReceiptError.invalidCoordinates("image coordinates must be finite")
        }
        guard imageX >= 0, imageX < imagePx.width,
              imageY >= 0, imageY < imagePx.height else {
            throw ObserveReceiptError.invalidCoordinates(
                "image coordinates (\(imageX), \(imageY)) out of bounds for [0, \(imagePx.width)) x [0, \(imagePx.height))"
            )
        }
        let globalX = Double(sourceRectPt.origin.x) + (imageX * Double(sourceRectPt.size.width)) / imagePx.width
        let globalY = Double(sourceRectPt.origin.y) + (imageY * Double(sourceRectPt.size.height)) / imagePx.height
        guard globalX.isFinite, globalY.isFinite else {
            throw ObserveReceiptError.invalidCoordinates("translated global coordinates are not finite")
        }
        return CGPoint(x: globalX, y: globalY)
    }
}

/// Target geometry checked against `receipt.redactions`.
enum ObserveReceiptTarget: Equatable, Sendable {
    case none
    case point(CGPoint)
    case segment(from: CGPoint, to: CGPoint)
}

// MARK: - Guard Implementation

enum ObserveReceiptGuard {

    // MARK: - Parsing

    /// Parse optional `receipt` from RPC params.
    /// Returns `nil` when no `receipt` key is supplied (backwards-compatible human/CLI callers).
    /// Throws `.invalidReceipt` (-32602) when `receipt` is present but malformed.
    static func parseOptionalReceipt(from params: [String: AnyCodable]?) throws -> ObserveReceipt? {
        guard let rawWrapped = params?["receipt"] else {
            return nil
        }
        let raw = unwrap(rawWrapped)
        if isNullValue(raw) {
            return nil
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

        // imagePx (required {width, height}, finite and strictly positive)
        guard let rawImagePx = dict["imagePx"] else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: imagePx is required")
        }
        let imagePx = try parseValidImageSize(rawImagePx, fieldName: "imagePx")

        // scale (optional finite positive number)
        let scale: Double?
        if let rawScale = dict["scale"], !isNullValue(unwrap(rawScale)) {
            guard let parsed = extractFiniteDouble(rawScale), parsed > 0 else {
                throw ObserveReceiptError.invalidReceipt("invalid receipt: scale must be finite and > 0")
            }
            scale = parsed
        } else {
            scale = nil
        }

        // redactions (optional array of {rectPt, tier, reason}; invalid items fail closed)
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

        // ptsNs (optional non-negative integer)
        let ptsNs = try parseOptionalUInt64(dict, keys: ["ptsNs"], fieldName: "ptsNs")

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
        let hasGlobalX = hasNonNullParam(params, xKey)
        let hasGlobalY = hasNonNullParam(params, yKey)
        let hasAnyGlobal = hasGlobalX || hasGlobalY

        let hasImageX = hasNonNullParam(params, imageXKey)
        let hasImageY = hasNonNullParam(params, imageYKey)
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
            guard hasGlobalX && hasGlobalY else {
                throw ObserveReceiptError.invalidCoordinates(
                    "both \(xKey) and \(yKey) must be provided together"
                )
            }
            guard let x = extractFiniteParamDouble(params, xKey),
                  let y = extractFiniteParamDouble(params, yKey) else {
                throw ObserveReceiptError.invalidCoordinates(
                    "\(xKey) and \(yKey) must be finite numbers"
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
        guard let currentGeometryRevision, currentGeometryRevision >= 0 else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: current geometry revision is unavailable"
            )
        }
        guard receipt.geometryRevision == UInt64(currentGeometryRevision) else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: receipt geometryRevision \(receipt.geometryRevision) != current \(currentGeometryRevision)"
            )
        }

        guard let display = state.displays.first(where: { $0.uuid == receipt.displayUuid }) else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: display \(receipt.displayUuid) not found"
            )
        }

        let activeSpaceID = resolveActiveSpaceID(for: display, in: state)
        guard let activeSpaceID, activeSpaceID == receipt.spaceId else {
            throw ObserveReceiptError.staleReceipt(
                "ERR_STALE_RECEIPT: display \(receipt.displayUuid) activeSpaceID \(activeSpaceID ?? 0) != receipt spaceId \(receipt.spaceId)"
            )
        }
    }

    /// Check whether any target global point or drag segment hits any redaction rect.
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
            for redaction in receipt.redactions {
                if rect(redaction.rectPt, contains: p) {
                    let detail = redaction.reason ?? redaction.tier ?? "redacted"
                    throw ObserveReceiptError.redactedTarget(
                        "ERR_REDACTED_TARGET: point (\(p.x), \(p.y)) hits redacted region (\(detail))"
                    )
                }
            }
        case .segment(let from, let to):
            guard from.x.isFinite, from.y.isFinite, to.x.isFinite, to.y.isFinite else {
                throw ObserveReceiptError.invalidCoordinates("drag coordinates must be finite")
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
            }
        }
    }

    // MARK: - Geometry Math (Fail-Closed Closed-Interval Containment & Liang-Barsky Slab Test)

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

    /// Exact closed-rectangle vs line-segment intersection via Liang-Barsky slab clipping.
    static func segment(from a: CGPoint, to b: CGPoint, intersects rect: CGRect) -> Bool {
        guard rect.size.width > 0, rect.size.height > 0 else { return false }

        let minX = Double(rect.origin.x)
        let maxX = Double(rect.origin.x + rect.size.width)
        let minY = Double(rect.origin.y)
        let maxY = Double(rect.origin.y + rect.size.height)

        let x0 = Double(a.x)
        let y0 = Double(a.y)
        let dx = Double(b.x) - x0
        let dy = Double(b.y) - y0

        var tMin = 0.0
        var tMax = 1.0

        if dx == 0.0 {
            if x0 < minX || x0 > maxX {
                return false
            }
        } else {
            let invDx = 1.0 / dx
            let t1 = (minX - x0) * invDx
            let t2 = (maxX - x0) * invDx
            tMin = max(tMin, min(t1, t2))
            tMax = min(tMax, max(t1, t2))
            if tMin > tMax {
                return false
            }
        }

        if dy == 0.0 {
            if y0 < minY || y0 > maxY {
                return false
            }
        } else {
            let invDy = 1.0 / dy
            let t1 = (minY - y0) * invDy
            let t2 = (maxY - y0) * invDy
            tMin = max(tMin, min(t1, t2))
            tMax = min(tMax, max(t1, t2))
            if tMin > tMax {
                return false
            }
        }

        return tMin <= tMax
    }

    // MARK: - Private Helpers

    private static func resolveActiveSpaceID(for display: DisplayState, in state: WindowManagerState) -> UInt64? {
        if display.currentSpaceID != 0 {
            return display.currentSpaceID
        }
        for space in state.spaces.values {
            if space.displayUUID == display.uuid && space.isActive && space.id != 0 {
                return space.id
            }
        }
        return nil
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
        guard let width = extractFiniteDouble(dict["width"]),
              let height = extractFiniteDouble(dict["height"]) else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: \(fieldName) must have finite width and height")
        }
        guard width > 0, height > 0 else {
            throw ObserveReceiptError.invalidReceipt("invalid receipt: \(fieldName) width and height must be > 0")
        }
        return ObserveImageSize(width: width, height: height)
    }

    private static func parseRedactions(_ raw: Any?) throws -> [ObserveRedaction] {
        guard let raw else { return [] }
        let unwrapped = unwrap(raw)
        if isNullValue(unwrapped) { return [] }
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

    private static func hasNonNullParam(_ params: [String: AnyCodable]?, _ key: String) -> Bool {
        guard let wrapped = params?[key] else { return false }
        return !isNullValue(unwrap(wrapped))
    }

    private static func extractFiniteParamDouble(_ params: [String: AnyCodable]?, _ key: String) -> Double? {
        guard let wrapped = params?[key] else { return nil }
        let v = unwrap(wrapped)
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
