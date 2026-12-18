import XCTest
import ApplicationServices
@testable import GridServer

final class ApplicationObserverRegistrationPolicyTests: XCTestCase {

    // MARK: - shouldAbortRegistration

    func test_cannotComplete_abortsRegistration() {
        XCTAssertEqual(AXError.cannotComplete.rawValue, -25204)
        XCTAssertTrue(
            ApplicationObserver.shouldAbortRegistration(on: .cannotComplete),
            ".cannotComplete (-25204) must short-circuit remaining notification registrations"
        )
    }

    func test_nonTimeoutErrors_doNotAbortRegistration() {
        let nonAborting: [AXError] = [
            .success,
            .failure,
            .illegalArgument,
            .invalidUIElement,
            .invalidUIElementObserver,
            .attributeUnsupported,
            .actionUnsupported,
            .notificationUnsupported,
            .notImplemented,
            .notificationAlreadyRegistered,
            .notificationNotRegistered,
            .apiDisabled,
            .noValue,
            .parameterizedAttributeUnsupported,
            .notEnoughPrecision,
        ]

        for err in nonAborting {
            XCTAssertFalse(
                ApplicationObserver.shouldAbortRegistration(on: err),
                "\(err) must not short-circuit registration of remaining notifications"
            )
        }
    }

    // MARK: - registerNotifications

    func test_allNotificationsSucceed() {
        var attempted: [String] = []
        var failures: [(String, AXError)] = []

        let result = ApplicationObserver.registerNotifications(
            register: { notif in
                attempted.append(notif as String)
                return .success
            },
            onFailure: { notif, err in
                failures.append((notif as String, err))
            }
        )

        let expectedCount = ApplicationObserver.observedNotifications.count
        XCTAssertEqual(expectedCount, 8)
        XCTAssertEqual(result, ApplicationObserver.RegistrationResult(
            successCount: expectedCount,
            attemptedCount: expectedCount,
            abortedOnTimeout: false
        ))
        XCTAssertEqual(attempted.count, expectedCount)
        XCTAssertTrue(failures.isEmpty)
    }

    func test_abortsImmediatelyOnFirstCannotComplete() {
        var attempted: [String] = []
        var failures: [(String, AXError)] = []

        let result = ApplicationObserver.registerNotifications(
            register: { notif in
                attempted.append(notif as String)
                return .cannotComplete
            },
            onFailure: { notif, err in
                failures.append((notif as String, err))
            }
        )

        XCTAssertEqual(result, ApplicationObserver.RegistrationResult(
            successCount: 0,
            attemptedCount: 1,
            abortedOnTimeout: true
        ))
        XCTAssertEqual(attempted, [ApplicationObserver.observedNotifications[0] as String])
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures[0].0, ApplicationObserver.observedNotifications[0] as String)
        XCTAssertEqual(failures[0].1, .cannotComplete)
    }

    func test_abortsMidLoopOnCannotComplete_preservingPriorSuccesses() {
        var callIndex = 0
        var failures: [(String, AXError)] = []

        let result = ApplicationObserver.registerNotifications(
            register: { _ in
                defer { callIndex += 1 }
                if callIndex < 2 {
                    return .success
                }
                return .cannotComplete
            },
            onFailure: { notif, err in
                failures.append((notif as String, err))
            }
        )

        XCTAssertEqual(result, ApplicationObserver.RegistrationResult(
            successCount: 2,
            attemptedCount: 3,
            abortedOnTimeout: true
        ))
        XCTAssertEqual(callIndex, 3)
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures[0].0, ApplicationObserver.observedNotifications[2] as String)
        XCTAssertEqual(failures[0].1, .cannotComplete)
    }

    func test_continuesPastNonTimeoutErrors() {
        let failingNotif = ApplicationObserver.observedNotifications[1] as String
        let duplicateNotif = ApplicationObserver.observedNotifications[4] as String
        var failures: [(String, AXError)] = []

        let result = ApplicationObserver.registerNotifications(
            register: { notif in
                let name = notif as String
                if name == failingNotif { return .notificationUnsupported }
                if name == duplicateNotif { return .notificationAlreadyRegistered }
                return .success
            },
            onFailure: { notif, err in
                failures.append((notif as String, err))
            }
        )

        let total = ApplicationObserver.observedNotifications.count
        XCTAssertEqual(result, ApplicationObserver.RegistrationResult(
            successCount: total - 2,
            attemptedCount: total,
            abortedOnTimeout: false
        ))
        XCTAssertEqual(failures.count, 2)
        XCTAssertEqual(failures[0].0, failingNotif)
        XCTAssertEqual(failures[0].1, .notificationUnsupported)
        XCTAssertEqual(failures[1].0, duplicateNotif)
        XCTAssertEqual(failures[1].1, .notificationAlreadyRegistered)
    }

    func test_emptyNotificationsList() {
        var registerCalls = 0
        let result = ApplicationObserver.registerNotifications(
            [],
            register: { _ in
                registerCalls += 1
                return .success
            }
        )

        XCTAssertEqual(registerCalls, 0)
        XCTAssertEqual(result, ApplicationObserver.RegistrationResult(
            successCount: 0,
            attemptedCount: 0,
            abortedOnTimeout: false
        ))
    }
}
