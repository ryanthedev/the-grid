import XCTest
import Foundation
import CoreGraphics
@testable import GridServer

final class InstanceLockAndFocusGuardTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("grid-instance-lock-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: - InstanceLock

    func testInstanceLockAcquiresAndWritesCurrentPID() throws {
        let sockA = tempDir.appendingPathComponent("a.sock").path
        let sockB = tempDir.appendingPathComponent("b.sock").path
        let lockPathA = InstanceLock.lockPath(forSocketPath: sockA)
        let lockPathB = InstanceLock.lockPath(forSocketPath: sockB)
        XCTAssertNotEqual(lockPathA, lockPathB, "distinct socket paths must map to distinct lockfiles")
        XCTAssertTrue(lockPathA.hasSuffix("/a.sock.lock"), "expected <realpath(dir)>/<basename>.lock, got \(lockPathA)")

        // Symlinked parent directory must map to the exact same lockfile even
        // when the socket file does not exist.
        let symlinkParent = tempDir.appendingPathComponent("link-dir")
        let realParent = tempDir.appendingPathComponent("real-dir")
        try FileManager.default.createDirectory(at: realParent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkParent, withDestinationURL: realParent)
        let viaReal = InstanceLock.lockPath(forSocketPath: realParent.appendingPathComponent("grid.sock").path)
        let viaLink = InstanceLock.lockPath(forSocketPath: symlinkParent.appendingPathComponent("grid.sock").path)
        XCTAssertEqual(viaReal, viaLink, "symlinked parent dir must canonicalize to the same lockfile")

        let result = InstanceLock.acquire(forSocketPath: sockA)
        guard case .acquired(let lock) = result else {
            return XCTFail("Expected .acquired, got \(result)")
        }
        defer { lock.release() }

        XCTAssertTrue(lock.isHeld)
        XCTAssertEqual(lock.path, lockPathA)
        let contents = try String(contentsOfFile: lock.path, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(contents, "\(getpid())")
    }

    func testInstanceLockRejectsSecondAcquireWithHolderPID() throws {
        let lockPath = tempDir.appendingPathComponent("server.lock").path

        guard case .acquired(let first) = InstanceLock.acquire(atPath: lockPath) else {
            return XCTFail("Expected first acquire to succeed")
        }
        defer { first.release() }

        let second = InstanceLock.acquire(atPath: lockPath)
        guard case .alreadyRunning(let holderPID, let reportedPath) = second else {
            return XCTFail("Expected .alreadyRunning on second acquire, got \(second)")
        }

        XCTAssertEqual(holderPID, getpid())
        XCTAssertEqual(reportedPath, lockPath)

        // Second failed acquire must not have truncated the holder PID.
        let contents = try String(contentsOfFile: lockPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(contents, "\(getpid())")
    }

    func testInstanceLockReleaseAllowsReacquire() {
        let lockPath = tempDir.appendingPathComponent("reacquire.lock").path

        guard case .acquired(let first) = InstanceLock.acquire(atPath: lockPath) else {
            return XCTFail("Expected first acquire to succeed")
        }
        XCTAssertTrue(first.isHeld)

        first.release()
        XCTAssertFalse(first.isHeld)

        let second = InstanceLock.acquire(atPath: lockPath)
        guard case .acquired(let reacquired) = second else {
            return XCTFail("Expected reacquire after release to succeed, got \(second)")
        }
        defer { reacquired.release() }
        XCTAssertTrue(reacquired.isHeld)
    }

    // MARK: - PSN and SLPS Guards

    func testResolveValidPSNRejectsInvalidPIDErrorAndZeroPSN() {
        // Non-positive PIDs must be rejected without calling the resolver.
        var resolverCalled = false
        let neverResolver: (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus = { _, _ in
            resolverCalled = true
            return OSStatus(noErr)
        }
        XCTAssertNil(WindowManipulator.resolveValidPSN(pid: 0, resolver: neverResolver))
        XCTAssertNil(WindowManipulator.resolveValidPSN(pid: -42, resolver: neverResolver))
        XCTAssertFalse(resolverCalled)

        // Non-noErr lookup status must be rejected even if PSN bytes were written.
        let errorResolver: (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus = { _, psn in
            psn.pointee = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 99)
            return -600 // procNotFound
        }
        XCTAssertNil(WindowManipulator.resolveValidPSN(pid: 1234, resolver: errorResolver))

        // noErr with a zero PSN (0, 0) must be rejected.
        let zeroPSNResolver: (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus = { _, psn in
            psn.pointee = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
            return OSStatus(noErr)
        }
        XCTAssertNil(WindowManipulator.resolveValidPSN(pid: 1234, resolver: zeroPSNResolver))

        // noErr with a non-zero PSN must succeed.
        let validResolver: (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus = { _, psn in
            psn.pointee = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 777)
            return OSStatus(noErr)
        }
        let resolved = WindowManipulator.resolveValidPSN(pid: 1234, resolver: validResolver)
        XCTAssertEqual(resolved?.highLongOfPSN, 0)
        XCTAssertEqual(resolved?.lowLongOfPSN, 777)
    }

    func testSLPSSetFrontProcessRejectsZeroPSNAndZeroWindowID() {
        var zeroPSN = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        var validPSN = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 42)
        var dummyEvent = [UInt8](repeating: 0, count: 0xf8)

        let zeroPSNErr = withUnsafePointer(to: &zeroPSN) { ptr in
            SLPSSetFrontProcessWithOptions(ptr, 12345, kCPSUserGenerated)
        }
        XCTAssertEqual(zeroPSNErr, .illegalArgument)

        let zeroWIDErr = withUnsafePointer(to: &validPSN) { ptr in
            SLPSSetFrontProcessWithOptions(ptr, 0, kCPSUserGenerated)
        }
        XCTAssertEqual(zeroWIDErr, .illegalArgument)

        let postZeroPSNErr = withUnsafePointer(to: &zeroPSN) { ptr in
            dummyEvent.withUnsafeMutableBufferPointer { buf in
                SLPSPostEventRecordTo(ptr, buf.baseAddress!)
            }
        }
        XCTAssertEqual(postZeroPSNErr, .illegalArgument)
    }

    func testCheckLiveWindowDistinguishesLiveOwnerMismatchAndNotFound() {
        let ownerKey = kCGWindowOwnerPID as String

        let liveResult = WindowManipulator.checkLiveWindow(windowID: 100, expectedPID: 500) { _ in
            [[ownerKey: NSNumber(value: 500)]]
        }
        XCTAssertEqual(liveResult, .live)

        let mismatchResult = WindowManipulator.checkLiveWindow(windowID: 100, expectedPID: 500) { _ in
            [[ownerKey: NSNumber(value: 777)]]
        }
        XCTAssertEqual(mismatchResult, .ownerMismatch(actualPID: 777))

        let emptyResult = WindowManipulator.checkLiveWindow(windowID: 100, expectedPID: 500) { _ in
            []
        }
        XCTAssertEqual(emptyResult, .notFound)

        let invalidArgsResult = WindowManipulator.checkLiveWindow(windowID: 0, expectedPID: 500) { _ in
            [[ownerKey: NSNumber(value: 500)]]
        }
        XCTAssertEqual(invalidArgsResult, .notFound)
    }
}
