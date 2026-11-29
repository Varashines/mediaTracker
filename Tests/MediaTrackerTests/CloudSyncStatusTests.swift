import XCTest
@testable import MediaTracker

@MainActor
final class CloudSyncStatusTests: XCTestCase {
    func testTransitionsExposeFailureAndRetryState() {
        let status = CloudSyncStatus.shared
        defer {
            status.isSyncing = false
            status.lastError = nil
            status.retryRequested = false
            status.lastSuccess = nil
        }

        status.begin()
        XCTAssertTrue(status.isSyncing)
        XCTAssertNil(status.lastError)

        status.fail("Network unavailable")
        XCTAssertFalse(status.isSyncing)
        XCTAssertEqual(status.lastError, "Network unavailable")

        status.retryRequested = true
        status.begin()
        XCTAssertFalse(status.retryRequested)
        XCTAssertNil(status.lastError)

        status.succeed()
        XCTAssertFalse(status.isSyncing)
        XCTAssertNotNil(status.lastSuccess)

        status.fail("Try again")
        status.dismissError()
        XCTAssertNil(status.lastError)
        XCTAssertFalse(status.retryRequested)
    }
}
