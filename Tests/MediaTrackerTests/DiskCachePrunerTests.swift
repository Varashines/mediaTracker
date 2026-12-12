import XCTest
@testable import MediaTracker

@MainActor
final class DiskCachePrunerTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskCachePrunerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ data: Data, to url: URL, modified: Date) throws {
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    func testPruneRemovesExpiredThenOldestUntilUnderByteCap() throws {
        let directory = try makeDirectory()
        let now = Date()
        let expired = directory.appendingPathComponent("expired")
        let oldest = directory.appendingPathComponent("oldest")
        let middle = directory.appendingPathComponent("middle")
        let newest = directory.appendingPathComponent("newest")
        try write(Data(repeating: 1, count: 10), to: expired, modified: now.addingTimeInterval(-200))
        try write(Data(repeating: 2, count: 10), to: oldest, modified: now.addingTimeInterval(-30))
        try write(Data(repeating: 3, count: 10), to: middle, modified: now.addingTimeInterval(-20))
        try write(Data(repeating: 4, count: 10), to: newest, modified: now.addingTimeInterval(-10))

        DiskCachePruner.prune(directory: directory, maxAge: 100, maxBytes: 20, now: now)

        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldest.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: middle.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newest.path))
    }

    func testRecoveryBackupRetentionRemovesSidecarsAndMetadata() throws {
        let directory = try makeDirectory()
        let now = Date()
        for index in 0..<4 {
            let store = directory.appendingPathComponent("default_corrupted_v10_0_\(index).store")
            try write(Data([UInt8(index)]), to: store, modified: now.addingTimeInterval(Double(index)))
            try write(Data(), to: URL(fileURLWithPath: store.path + "-wal"), modified: now)
            try write(Data(), to: store.deletingPathExtension().appendingPathExtension("version"), modified: now)
        }

        DiskCachePruner.pruneRecoveryBackups(in: directory, keep: 2)

        let remaining = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).map(\.lastPathComponent)
        XCTAssertEqual(remaining.filter { $0.hasSuffix(".store") }.count, 2)
        XCTAssertEqual(remaining.filter { $0.hasSuffix(".store-wal") }.count, 2)
        XCTAssertEqual(remaining.filter { $0.hasSuffix(".version") }.count, 2)
    }

    func testAutomatedBackupRetentionKeepsNewestJSONFiles() throws {
        let directory = try makeDirectory()
        let now = Date()
        for index in 0..<7 {
            let file = directory.appendingPathComponent("backup-\(index).json")
            try write(Data([UInt8(index)]), to: file, modified: now.addingTimeInterval(Double(index)))
        }

        DiskCachePruner.pruneAutomatedBackups(in: directory, keep: 3)

        let remaining = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).map(\.lastPathComponent)
        XCTAssertEqual(remaining.sorted(), ["backup-4.json", "backup-5.json", "backup-6.json"])
    }

    func testPreChangeBackupRetentionKeepsNewestCopiesAndRemovesSidecars() throws {
        let storeDirectory = try makeDirectory()
        let backups = storeDirectory.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let now = Date()
        for index in 0..<6 {
            let store = backups.appendingPathComponent("default.store.pre-change\(index)-20261206-120000")
            try write(Data([UInt8(index)]), to: store, modified: now.addingTimeInterval(Double(index)))
            try write(Data(), to: URL(fileURLWithPath: store.path + "-wal"), modified: now)
        }
        // Unrelated files must survive.
        try write(Data(), to: backups.appendingPathComponent("notes.txt"), modified: now)

        DiskCachePruner.prunePreChangeBackups(in: storeDirectory, keep: 3)

        let remaining = try FileManager.default.contentsOfDirectory(
            at: backups,
            includingPropertiesForKeys: nil
        ).map(\.lastPathComponent)
        XCTAssertEqual(remaining.filter { $0.hasPrefix("default.store.pre-") && !$0.hasSuffix("-wal") }.count, 3)
        XCTAssertEqual(remaining.filter { $0.hasSuffix("-wal") }.count, 3)
        XCTAssertTrue(remaining.contains("notes.txt"))
    }

    func testAutomatedBackupRetentionCoversCompressedArchives() throws {
        let directory = try makeDirectory()
        let now = Date()

        for index in 0..<3 {
            let json = directory.appendingPathComponent("old-\(index).json")
            try write(Data([UInt8(index)]), to: json, modified: now.addingTimeInterval(Double(index)))
        }
        for index in 0..<3 {
            let archive = directory.appendingPathComponent("new-\(index).mtbackup")
            try write(Data([UInt8(index)]), to: archive, modified: now.addingTimeInterval(Double(index + 10)))
        }

        DiskCachePruner.pruneAutomatedBackups(in: directory, keep: 3)

        let remaining = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).map(\.lastPathComponent)
        XCTAssertEqual(remaining.sorted(), ["new-0.mtbackup", "new-1.mtbackup", "new-2.mtbackup"])
    }
}
