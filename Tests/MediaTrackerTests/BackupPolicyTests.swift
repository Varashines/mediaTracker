import XCTest
@testable import MediaTracker

final class BackupPolicyTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testWritesWhenNoBackupExistsEvenIfRecentlyAttempted() {
        XCTAssertEqual(
            BackupPolicy.decide(
                now: now,
                lastAttempt: now.addingTimeInterval(-60),
                hasExistingBackup: false,
                latestHash: nil,
                newHash: "a",
                force: false
            ),
            .write,
            "a missing file must win over the recorded attempt time"
        )
    }

    func testTooSoonWithinFiveHours() {
        XCTAssertEqual(
            BackupPolicy.decide(
                now: now,
                lastAttempt: now.addingTimeInterval(-60 * 60),
                hasExistingBackup: true,
                latestHash: "a",
                newHash: "b",
                force: false
            ),
            .tooSoon
        )
    }

    func testUnchangedAfterTheIntervalIsSkipped() {
        XCTAssertEqual(
            BackupPolicy.decide(
                now: now,
                lastAttempt: now.addingTimeInterval(-6 * 60 * 60),
                hasExistingBackup: true,
                latestHash: "a",
                newHash: "a",
                force: false
            ),
            .unchanged
        )
    }

    func testChangedContentAfterTheIntervalWrites() {
        XCTAssertEqual(
            BackupPolicy.decide(
                now: now,
                lastAttempt: now.addingTimeInterval(-6 * 60 * 60),
                hasExistingBackup: true,
                latestHash: "a",
                newHash: "b",
                force: false
            ),
            .write
        )
    }

    func testForceBypassesBothGates() {
        XCTAssertEqual(
            BackupPolicy.decide(
                now: now,
                lastAttempt: now,
                hasExistingBackup: true,
                latestHash: "a",
                newHash: "a",
                force: true
            ),
            .write
        )
    }
}
