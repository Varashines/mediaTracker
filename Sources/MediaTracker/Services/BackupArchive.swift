import CryptoKit
import Foundation

/// Container for a compressed backup.
///
/// Layout:
/// ```
/// "MTBK" | UInt32 big-endian manifest length | manifest JSON | LZFSE(payload JSON)
/// ```
///
/// Plain JSON is still accepted everywhere: a file without the magic prefix is
/// treated as a legacy payload, so old backups keep importing.
enum BackupArchive {
    static let magic = Data("MTBK".utf8)
    static let formatVersion = 1

    struct Manifest: Codable, Sendable {
        let formatVersion: Int
        let appVersion: String
        let createdAt: Date
        let payloadBytes: Int
        let sha256: String
        let itemCount: Int
        let collectionCount: Int
        let cycleCount: Int
        let eventCount: Int
    }

    enum ArchiveError: LocalizedError {
        case corruptHeader
        case unsupportedFormat(Int)
        case checksumMismatch

        var errorDescription: String? {
            switch self {
            case .corruptHeader: return "This backup file is truncated or not a MediaTracker backup."
            case .unsupportedFormat(let version): return "This backup uses format \(version), which this build cannot read."
            case .checksumMismatch: return "This backup failed its integrity check and may be corrupt."
            }
        }
    }

    /// Wraps a JSON payload in a compressed, checksummed archive.
    static func encode(
        payload: Data,
        itemCount: Int,
        collectionCount: Int,
        cycleCount: Int,
        eventCount: Int
    ) throws -> Data {
        let compressed = try (payload as NSData).compressed(using: .lzfse) as Data
        let manifest = Manifest(
            formatVersion: formatVersion,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            createdAt: Date(),
            payloadBytes: payload.count,
            sha256: sha256(payload),
            itemCount: itemCount,
            collectionCount: collectionCount,
            cycleCount: cycleCount,
            eventCount: eventCount
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let manifestData = try encoder.encode(manifest)

        var archive = Data(magic)
        var length = UInt32(manifestData.count).bigEndian
        withUnsafeBytes(of: &length) { archive.append(contentsOf: $0) }
        archive.append(manifestData)
        archive.append(compressed)
        return archive
    }

    static func isArchive(_ data: Data) -> Bool {
        data.count >= magic.count && data.prefix(magic.count) == magic
    }

    /// Returns the JSON payload, decompressing and verifying an archive when
    /// present and passing legacy plain JSON through unchanged.
    static func payload(from data: Data) throws -> Data {
        guard isArchive(data) else { return data }
        guard data.count >= magic.count + 4 else { throw ArchiveError.corruptHeader }

        let lengthBytes = [UInt8](data[magic.count..<(magic.count + 4)])
        let manifestLength = lengthBytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let manifestStart = magic.count + 4
        let manifestEnd = manifestStart + Int(manifestLength)
        guard data.count >= manifestEnd else { throw ArchiveError.corruptHeader }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(Manifest.self, from: data.subdata(in: manifestStart..<manifestEnd))
        guard manifest.formatVersion <= formatVersion else {
            throw ArchiveError.unsupportedFormat(manifest.formatVersion)
        }

        let compressed = data.subdata(in: manifestEnd..<data.count)
        let payload = try (compressed as NSData).decompressed(using: .lzfse) as Data
        guard payload.count == manifest.payloadBytes, sha256(payload) == manifest.sha256 else {
            throw ArchiveError.checksumMismatch
        }
        return payload
    }

    /// Reads just the manifest, for diagnostics without decoding the library.
    static func manifest(from data: Data) throws -> Manifest? {
        guard isArchive(data) else { return nil }
        guard data.count >= magic.count + 4 else { throw ArchiveError.corruptHeader }
        let lengthBytes = [UInt8](data[magic.count..<(magic.count + 4)])
        let manifestLength = lengthBytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let start = magic.count + 4
        let end = start + Int(manifestLength)
        guard data.count >= end else { throw ArchiveError.corruptHeader }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Manifest.self, from: data.subdata(in: start..<end))
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// When an automatic backup should be written.
///
/// Checks run every 30 minutes while the app is open, but a backup is written at
/// most every five hours and only when the payload changed. A missing backup on
/// disk always wins: the recorded timestamps are bookkeeping, not evidence.
enum BackupPolicy {
    static let minimumInterval: TimeInterval = 5 * 60 * 60

    enum Decision: Equatable {
        case write
        case tooSoon
        case unchanged
    }

    static func decide(
        now: Date,
        lastAttempt: Date?,
        hasExistingBackup: Bool,
        latestHash: String?,
        newHash: String,
        force: Bool
    ) -> Decision {
        if force { return .write }
        if !hasExistingBackup { return .write }
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < minimumInterval {
            return .tooSoon
        }
        if let latestHash, latestHash == newHash {
            return .unchanged
        }
        return .write
    }
}

