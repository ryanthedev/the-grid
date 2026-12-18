import XCTest
import ApplicationServices
@testable import GridServer

final class AXRecoveryAndDisabledPolicyTests: XCTestCase {

    // MARK: - AX .apiDisabled Diagnostic Gating

    func testAXDisabledDiagnosticLogsOncePerCooldownPerPID() {
        let gate = AXDisabledDiagnosticGate(cooldown: 60.0)
        var emitted: [(event: String, pid: Int?, app: String?, err: Int?, windows: Int?)] = []

        let emit: (String, [String: Any]) -> Void = { ev, data in
            emitted.append((
                event: ev,
                pid: data["pid"] as? Int,
                app: data["app"] as? String,
                err: data["err"] as? Int,
                windows: data["windows"] as? Int
            ))
        }

        // First .apiDisabled for pid 100 emits ax.app.disabled with pid and app name
        XCTAssertTrue(StateManager.logAXAPIDisabledIfAllowed(
            error: .apiDisabled,
            pid: 100,
            appName: "Ghostty",
            windowCount: 2,
            gate: gate,
            now: 1000.0,
            emit: emit
        ))
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted[0].event, "ax.app.disabled")
        XCTAssertEqual(emitted[0].pid, 100)
        XCTAssertEqual(emitted[0].app, "Ghostty")
        XCTAssertEqual(emitted[0].err, Int(AXError.apiDisabled.rawValue))
        XCTAssertEqual(emitted[0].windows, 2)

        // Second .apiDisabled for pid 100 within 60s cooldown is suppressed
        XCTAssertFalse(StateManager.logAXAPIDisabledIfAllowed(
            error: .apiDisabled,
            pid: 100,
            appName: "Ghostty",
            windowCount: 2,
            gate: gate,
            now: 1059.9,
            emit: emit
        ))
        XCTAssertEqual(emitted.count, 1)

        // Different PID logs independently
        XCTAssertTrue(StateManager.logAXAPIDisabledIfAllowed(
            error: .apiDisabled,
            pid: 200,
            appName: "Safari",
            windowCount: 1,
            gate: gate,
            now: 1010.0,
            emit: emit
        ))
        XCTAssertEqual(emitted.count, 2)
        XCTAssertEqual(emitted[1].pid, 200)
        XCTAssertEqual(emitted[1].app, "Safari")

        // After 60s cooldown elapses for pid 100, logs again
        XCTAssertTrue(StateManager.logAXAPIDisabledIfAllowed(
            error: .apiDisabled,
            pid: 100,
            appName: "Ghostty",
            windowCount: 3,
            gate: gate,
            now: 1060.0,
            emit: emit
        ))
        XCTAssertEqual(emitted.count, 3)
        XCTAssertEqual(emitted[2].windows, 3)
    }

    func testAXDisabledDiagnosticIgnoresOtherAXErrorsAndResetsOnRemove() {
        let gate = AXDisabledDiagnosticGate(cooldown: 60.0)
        let nonDisabledErrors: [AXError] = [
            .success,
            .cannotComplete,
            .noValue,
            .attributeUnsupported,
            .invalidUIElement,
            .failure,
        ]

        for err in nonDisabledErrors {
            XCTAssertFalse(
                gate.shouldLog(error: err, pid: 100, now: 1000.0),
                "Error \(err.rawValue) must not trigger ax.app.disabled"
            )
        }

        XCTAssertTrue(gate.shouldLog(error: .apiDisabled, pid: 100, now: 1000.0))
        XCTAssertFalse(gate.shouldLog(error: .apiDisabled, pid: 100, now: 1010.0))

        // Terminated PID removal clears cooldown for that PID
        gate.remove(pid: 100)
        XCTAssertTrue(gate.shouldLog(error: .apiDisabled, pid: 100, now: 1010.0))
    }

    // MARK: - Observer Give-Up Activation Recovery Policy

    func testObserverRecoveryRetriesAfterCooldownAndStartsFreshCooldownOnSecondGiveUp() {
        var tracker = ObserverRecoveryTracker(cooldown: 30.0)

        // Unknown PID never retries
        XCTAssertFalse(tracker.isFailed(pid: 42))
        XCTAssertFalse(tracker.shouldRetryOnActivation(
            pid: 42, hasObserver: false, inFlight: false, now: 1000.0
        ))

        // Record giveUp at t=1000
        tracker.recordGiveUp(pid: 42, at: 1000.0)
        XCTAssertTrue(tracker.isFailed(pid: 42))

        // Activation before 30s cooldown does not retry and preserves failed tracking
        XCTAssertFalse(tracker.shouldRetryOnActivation(
            pid: 42, hasObserver: false, inFlight: false, now: 1029.9
        ))
        XCTAssertTrue(tracker.isFailed(pid: 42))

        // Activation while another attempt is in flight does not retry
        XCTAssertFalse(tracker.shouldRetryOnActivation(
            pid: 42, hasObserver: false, inFlight: true, now: 1035.0
        ))
        XCTAssertTrue(tracker.isFailed(pid: 42))

        // Activation at/after 30s cooldown retries and consumes the failed record
        XCTAssertTrue(tracker.shouldRetryOnActivation(
            pid: 42, hasObserver: false, inFlight: false, now: 1030.0
        ))
        XCTAssertFalse(tracker.isFailed(pid: 42))

        // Immediate second activation does not double-retry
        XCTAssertFalse(tracker.shouldRetryOnActivation(
            pid: 42, hasObserver: false, inFlight: false, now: 1031.0
        ))

        // If retry hits giveUp again at t=1034, a fresh 30s cooldown starts
        tracker.recordGiveUp(pid: 42, at: 1034.0)
        XCTAssertFalse(tracker.shouldRetryOnActivation(
            pid: 42, hasObserver: false, inFlight: false, now: 1063.9
        ))
        XCTAssertTrue(tracker.shouldRetryOnActivation(
            pid: 42, hasObserver: false, inFlight: false, now: 1064.0
        ))
    }

    func testObserverRecoveryClearsWhenObserverInstalledOrCleared() {
        var tracker = ObserverRecoveryTracker(cooldown: 30.0)
        tracker.recordGiveUp(pid: 55, at: 1000.0)
        tracker.recordGiveUp(pid: 66, at: 1000.0)

        // If an observer is already installed, activation does not retry and clears failed state
        XCTAssertFalse(tracker.shouldRetryOnActivation(
            pid: 55, hasObserver: true, inFlight: false, now: 1050.0
        ))
        XCTAssertFalse(tracker.isFailed(pid: 55))

        // Explicit clear (app terminated / observer stopped) removes tracking
        tracker.clear(pid: 66)
        XCTAssertFalse(tracker.isFailed(pid: 66))
        XCTAssertFalse(tracker.shouldRetryOnActivation(
            pid: 66, hasObserver: false, inFlight: false, now: 1050.0
        ))
    }
}
