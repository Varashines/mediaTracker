import XCTest
@testable import MediaTracker

final class BackupArchiveTests: XCTestCase {

    private func archive(_ payload: Data, items: Int = 0) throws -> Data {
        try BackupArchive.encode(
            payload: payload,
            itemCount: items,
            collectionCount: 0,
            cycleCount: 0,
            eventCount: 0
        )
    }

    func testArchiveRoundTripPreservesPayloadAndManifest() throws {
        let payload = Data(#"{"items":[],"version":2}"#.utf8)
        let archive = try archive(payload, items: 3)

        XCTAssertTrue(BackupArchive.isArchive(archive))
        XCTAssertEqual(try BackupArchive.payload(from: archive), payload)

        let manifest = try XCTUnwrap(try BackupArchive.manifest(from: archive))
        XCTAssertEqual(manifest.formatVersion, BackupArchive.formatVersion)
        XCTAssertEqual(manifest.payloadBytes, payload.count)
        XCTAssertEqual(manifest.itemCount, 3)
        XCTAssertEqual(manifest.sha256.count, 64)
    }

    /// Existing backups are plain JSON; they must keep importing untouched.
    func testLegacyPlainJSONPassesThrough() throws {
        let payload = Data(#"{"items":[],"version":1}"#.utf8)
        XCTAssertFalse(BackupArchive.isArchive(payload))
        XCTAssertEqual(try BackupArchive.payload(from: payload), payload)
    }

    func testCorruptArchiveFailsIntegrityCheck() throws {
        let payload = Data(String(repeating: "payload", count: 500).utf8)
        var archive = try archive(payload)
        archive[archive.count - 1] ^= 0xFF

        XCTAssertThrowsError(try BackupArchive.payload(from: archive))
    }

    func testStreamingSourceReadsAnArchive() throws {
        let json = Data(#"{"items":[],"version":2}"#.utf8)
        let source = try LibraryBackupSource(data: try archive(json))

        XCTAssertEqual(source.version, 2)
        XCTAssertEqual(source.itemCount, 0)
        XCTAssertEqual(source.collectionCount, 0)
    }

    func testBuilderArchiveRoundTripsThroughTheDecoder() throws {
        let backup = LibraryBackup(items: [], collections: [], watchCycles: [], watchEvents: [])
        let data = try LibraryBackupBuilder.encodeArchive(backup)
        let payload = try BackupArchive.payload(from: data)
        let decoded = try LibraryBackup.createDecoder().decode(LibraryBackup.self, from: payload)

        XCTAssertEqual(decoded.version, LibraryBackup.currentVersion)
        XCTAssertTrue(decoded.items.isEmpty)
    }

    /// Guards the original bug: the Data tab bypassed the archive encoder and
    /// wrote pretty JSON under a .mtbackup name.
    func testArchiveIsSmallerThanPlainJSON() throws {
        let payload = Data(String(repeating: #"{"title":"A repetitive title","overview":"a long repeated overview"}, "#, count: 400).utf8)
        let archive = try archive(payload)
        XCTAssertLessThan(archive.count, payload.count / 2)
    }

    /// Equal libraries must produce equal payload hashes, or the unchanged-skip
    /// would never fire because JSON key order varied between runs.
    func testEncodingIsDeterministicForEqualBackups() throws {
        let backup = LibraryBackup(items: [], collections: [], watchCycles: [], watchEvents: [])
        let first = try LibraryBackupBuilder.encode(backup)
        let second = try LibraryBackupBuilder.encode(backup)
        XCTAssertEqual(BackupArchive.sha256(first), BackupArchive.sha256(second))
    }
}
