import XCTest
@testable import MediaTracker

final class ArtworkRepairBackoffTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        suiteName = "ArtworkRepairBackoffTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testFirstAttemptIsAllowed() {
        let backoff = ArtworkRepairBackoff(defaults: defaults)
        XCTAssertTrue(backoff.shouldAttempt("movie_1"))
    }

    func testRecentAttemptIsSkippedUntilTheRetryInterval() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let backoff = ArtworkRepairBackoff(defaults: defaults, now: { now })
        backoff.recordAttempt(for: ["movie_1"])

        XCTAssertFalse(backoff.shouldAttempt("movie_1", at: now.addingTimeInterval(.days7 - 1)))
        XCTAssertTrue(backoff.shouldAttempt("movie_1", at: now.addingTimeInterval(.days7)))
    }

    func testAttemptsAreTrackedPerTitle() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let backoff = ArtworkRepairBackoff(defaults: defaults)
        backoff.recordAttempt(for: ["movie_1"], at: now)

        XCTAssertFalse(backoff.shouldAttempt("movie_1", at: now))
        XCTAssertTrue(backoff.shouldAttempt("movie_2", at: now))
    }

    func testEntriesOlderThanRetentionArePrunedOnWrite() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let backoff = ArtworkRepairBackoff(defaults: defaults, now: { now })

        backoff.recordAttempt(for: ["old"], at: now.addingTimeInterval(-.days30 - 1))
        backoff.recordAttempt(for: ["fresh"], at: now)

        XCTAssertTrue(backoff.shouldAttempt("old", at: now))
        XCTAssertFalse(backoff.shouldAttempt("fresh", at: now))
    }

    func testEmptyBatchDoesNotWrite() {
        let backoff = ArtworkRepairBackoff(defaults: defaults)
        backoff.recordAttempt(for: [])
        XCTAssertNil(defaults.dictionary(forKey: ArtworkRepairBackoff.defaultKey))
    }
}
