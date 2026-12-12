import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct LibraryBackup: Codable, Sendable {
    let items: [MediaItemData]
    var collections: [CollectionBackupData]?
    /// Version 2 adds the watch ledger. Absent in version 1 backups.
    var watchCycles: [WatchCycleBackupData]?
    var watchEvents: [WatchEventBackupData]?
    var version: Int = LibraryBackup.currentVersion

    /// Version 1: JSON dates encoded with the default strategy (seconds since
    /// 2001-01-01) and no ledger. Version 2: ISO-8601 dates plus the ledger.
    static let currentVersion = 2
    static let oldestSupportedVersion = 1

    static func createDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let doubleValue = try? container.decode(Double.self) {
                return decodeNumericDate(doubleValue)
            }
            if let stringValue = try? container.decode(String.self) {
                let isoFormatter = ISO8601DateFormatter()
                if let date = isoFormatter.date(from: stringValue) {
                    return date
                }
                let df = DateFormatter()
                df.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
                if let date = df.date(from: stringValue) {
                    return date
                }
                df.dateFormat = "yyyy-MM-dd"
                if let date = df.date(from: stringValue) {
                    return date
                }
            }
            return Date()
        }
        return decoder
    }

    /// Version 1 wrote default-strategy dates, i.e. seconds since the 2001
    /// reference date. Some external exports used Unix epoch seconds. Prefer the
    /// reference reading — it is what this app actually wrote — and only fall back
    /// to epoch when the reference reading is implausible. The old `> 1e9` test
    /// silently misread reference dates as epoch from 2032-09 onward.
    private static func decodeNumericDate(_ value: Double) -> Date {
        let reference = Date(timeIntervalSinceReferenceDate: value)
        let epoch = Date(timeIntervalSince1970: value)
        let earliest = Date(timeIntervalSince1970: -2_208_988_800) // 1900
        let latest = Date().addingTimeInterval(10 * 365 * 24 * 3600)
        func plausible(_ date: Date) -> Bool { date >= earliest && date <= latest }
        if plausible(reference) { return reference }
        if plausible(epoch) { return epoch }
        return reference
    }
}

/// One viewing pass in a portable backup. Mirrors `WatchCycle`.
struct WatchCycleBackupData: Codable, Sendable {
    let id: UUID
    let mediaID: String
    let kindRaw: String
    let startedAt: Date
    let completedAt: Date?
    let stateRaw: String
    let isBackfilled: Bool
    let isRewatch: Bool
    let isComplete: Bool
    let scopeEpisodeIDs: [String]
    let stateChangedAt: Date?
}

/// One immutable occurrence in a portable backup. Mirrors `WatchEvent`.
struct WatchEventBackupData: Codable, Sendable {
    let id: UUID
    let cycleID: UUID?
    let mediaID: String
    let episodeID: String?
    let watchedAt: Date
    let sourceRaw: String
    let timezoneIdentifier: String?
    let runtimeMinutes: Int?
    let voidedAt: Date?
    let deduplicationKey: String
    let isBackfilled: Bool
}

/// The small amount of backup metadata retained by the import wizard.
/// Item payloads (especially watched-episode arrays) are deliberately not retained.
struct LibraryBackupSampleItem: Sendable, Identifiable {
    let id: String
    let title: String
    let type: String
    let state: String
}

struct LibraryBackupSummary: Sendable {
    let version: Int
    let itemCount: Int
    let collectionCount: Int
    let sampleItems: [LibraryBackupSampleItem]
}

struct LibraryBackupInspection: Sendable {
    let source: LibraryBackupSource
    let summary: LibraryBackupSummary
    let existingMatchCount: Int
    let newItemsCount: Int
}

/// A memory-mapped backup whose item and collection arrays can be traversed
/// without materializing `[MediaItemData]` or `[CollectionBackupData]`.
///
/// The scanner only records byte ranges. JSONDecoder still owns schema decoding
/// and date compatibility, but receives one JSON value at a time.
struct LibraryBackupSource: Sendable {
    let data: Data
    let version: Int
    let itemCount: Int
    let collectionCount: Int
    let watchCycleCount: Int
    let watchEventCount: Int

    private let itemsBounds: Range<Int>
    private let collectionsBounds: Range<Int>?
    private let watchCyclesBounds: Range<Int>?
    private let watchEventsBounds: Range<Int>?

    init(data: Data) throws {
        // Compressed archives are decompressed before parsing; plain JSON is
        // passed through so older backups keep importing.
        let data = try BackupArchive.payload(from: data)
        var parser = LibraryBackupJSONParser(data: data)
        let header = try parser.parseHeader()
        guard header.version <= LibraryBackup.currentVersion else {
            throw LibraryBackupCompatibilityError(
                fileVersion: header.version,
                supported: LibraryBackup.currentVersion
            )
        }
        self.data = data
        self.version = header.version
        self.itemCount = header.itemCount
        self.collectionCount = header.collectionCount
        self.watchCycleCount = header.watchCycleCount
        self.watchEventCount = header.watchEventCount
        self.itemsBounds = header.itemsBounds
        self.collectionsBounds = header.collectionsBounds
        self.watchCyclesBounds = header.watchCyclesBounds
        self.watchEventsBounds = header.watchEventsBounds
    }

    /// Validates every item and collection before any SwiftData writes begin.
    /// Only the summary and a bounded preview sample survive this pass.
    func inspect(existingKeys: Set<String>, sampleLimit: Int = 5) throws -> LibraryBackupInspection {
        var samples: [LibraryBackupSampleItem] = []
        var matchCount = 0
        var newCount = 0
        var visitedCount = 0

        try forEachItem { item in
            try Task.checkCancellation()
            if samples.count < sampleLimit {
                samples.append(LibraryBackupSampleItem(
                    id: item.id,
                    title: item.title,
                    type: item.type,
                    state: item.state
                ))
            }
            let key = MediaItemData.importKey(id: item.id, typeRawValue: item.type)
            if existingKeys.contains(key) {
                matchCount += 1
            } else {
                newCount += 1
            }
            visitedCount += 1
        }

        // Match the old whole-backup decode's validation guarantee: a malformed
        // collection must be reported during analysis, not halfway through restore.
        try forEachCollection { _ in try Task.checkCancellation() }

        precondition(visitedCount == itemCount, "Backup item count changed while scanning immutable data")
        return LibraryBackupInspection(
            source: self,
            summary: LibraryBackupSummary(
                version: version,
                itemCount: itemCount,
                collectionCount: collectionCount,
                sampleItems: samples
            ),
            existingMatchCount: matchCount,
            newItemsCount: newCount
        )
    }

    func forEachItem(_ body: (MediaItemData) throws -> Void) throws {
        var values = LibraryBackupJSONArrayIterator(data: data, bounds: itemsBounds)
        while let range = try values.nextRange() {
            let item = try LibraryBackupJSONParser(data: data).decode(MediaItemData.self, from: range)
            try body(item)
        }
    }

    func forEachCollection(_ body: (CollectionBackupData) throws -> Void) throws {
        guard let collectionsBounds else { return }
        var values = LibraryBackupJSONArrayIterator(data: data, bounds: collectionsBounds)
        while let range = try values.nextRange() {
            let collection = try LibraryBackupJSONParser(data: data).decode(CollectionBackupData.self, from: range)
            try body(collection)
        }
    }

    /// Version 1 backups have no ledger arrays; both methods then visit nothing.
    func forEachWatchCycle(_ body: (WatchCycleBackupData) throws -> Void) throws {
        guard let watchCyclesBounds else { return }
        var values = LibraryBackupJSONArrayIterator(data: data, bounds: watchCyclesBounds)
        while let range = try values.nextRange() {
            let cycle = try LibraryBackupJSONParser(data: data).decode(WatchCycleBackupData.self, from: range)
            try body(cycle)
        }
    }

    func forEachWatchEvent(_ body: (WatchEventBackupData) throws -> Void) throws {
        guard let watchEventsBounds else { return }
        var values = LibraryBackupJSONArrayIterator(data: data, bounds: watchEventsBounds)
        while let range = try values.nextRange() {
            let event = try LibraryBackupJSONParser(data: data).decode(WatchEventBackupData.self, from: range)
            try body(event)
        }
    }
}

private struct LibraryBackupHeader {
    let version: Int
    let itemCount: Int
    let collectionCount: Int
    let itemsBounds: Range<Int>
    let collectionsBounds: Range<Int>?
    let watchCycleCount: Int
    let watchCyclesBounds: Range<Int>?
    let watchEventCount: Int
    let watchEventsBounds: Range<Int>?
}

/// A backup written by a newer app than this one is not safe to apply.
struct LibraryBackupCompatibilityError: LocalizedError {
    let fileVersion: Int
    let supported: Int

    var errorDescription: String? {
        "This backup was written by a newer version of MediaTracker (format \(fileVersion); this build supports up to \(supported)). Update the app and try again."
    }
}

private enum LibraryBackupParseError: LocalizedError {
    case invalidJSON(offset: Int, reason: String)
    case typeMismatch(key: String, expected: String)

    var errorDescription: String? {
        switch self {
        case let .invalidJSON(offset, reason):
            return "Invalid backup JSON at byte \(offset): \(reason)"
        case let .typeMismatch(key, expected):
            return "Backup field \"\(key)\" must be \(expected)."
        }
    }
}

/// Syntax-only JSON scanner for the outer backup object. It understands all JSON
/// value forms, escaped strings and UTF-8, so existing and future unknown fields
/// remain compatible without being decoded into an object graph.
private struct LibraryBackupJSONParser {
    let data: Data
    let limit: Int
    fileprivate var index: Int
    private let decoder = LibraryBackup.createDecoder()

    init(data: Data, index: Int = 0, limit: Int? = nil) {
        self.data = data
        self.index = index
        self.limit = limit ?? data.count
    }

    mutating func parseHeader() throws -> LibraryBackupHeader {
        skipWhitespace()
        try expect(0x7B) // {
        skipWhitespace()

        var version: Int?
        var itemsBounds: Range<Int>?
        var itemCount = 0
        var collectionsBounds: Range<Int>?
        var collectionCount = 0
        var watchCyclesBounds: Range<Int>?
        var watchCycleCount = 0
        var watchEventsBounds: Range<Int>?
        var watchEventCount = 0

        if consume(0x7D) { // }
            throw LibraryBackupParseError.typeMismatch(key: "items", expected: "an array")
        }

        while true {
            skipWhitespace()
            let key = try decodeString()
            skipWhitespace()
            try expect(0x3A) // :
            skipWhitespace()

            switch key {
            case "items":
                let array = try parseArray()
                itemsBounds = array.bounds
                itemCount = array.count
            case "collections":
                if consumeLiteral("null") {
                    collectionsBounds = nil
                    collectionCount = 0
                } else {
                    let array = try parseArray()
                    collectionsBounds = array.bounds
                    collectionCount = array.count
                }
            case "watchCycles":
                if consumeLiteral("null") {
                    watchCyclesBounds = nil
                    watchCycleCount = 0
                } else {
                    let array = try parseArray()
                    watchCyclesBounds = array.bounds
                    watchCycleCount = array.count
                }
            case "watchEvents":
                if consumeLiteral("null") {
                    watchEventsBounds = nil
                    watchEventCount = 0
                } else {
                    let array = try parseArray()
                    watchEventsBounds = array.bounds
                    watchEventCount = array.count
                }
            case "version":
                let start = index
                try skipValue()
                version = try decode(Int.self, from: start..<index)
            default:
                try skipValue()
            }

            skipWhitespace()
            if consume(0x7D) { break } // }
            try expect(0x2C) // ,
        }

        skipWhitespace()
        guard index == limit else {
            throw invalid("Trailing content after the backup object")
        }
        guard let itemsBounds else {
            throw LibraryBackupParseError.typeMismatch(key: "items", expected: "an array")
        }
        guard let version else {
            throw LibraryBackupParseError.typeMismatch(key: "version", expected: "an integer")
        }
        return LibraryBackupHeader(
            version: version,
            itemCount: itemCount,
            collectionCount: collectionCount,
            itemsBounds: itemsBounds,
            collectionsBounds: collectionsBounds,
            watchCycleCount: watchCycleCount,
            watchCyclesBounds: watchCyclesBounds,
            watchEventCount: watchEventCount,
            watchEventsBounds: watchEventsBounds
        )
    }

    mutating func parseArray() throws -> (bounds: Range<Int>, count: Int) {
        try expect(0x5B) // [
        let lowerBound = index
        var count = 0
        skipWhitespace()
        if consume(0x5D) { return (lowerBound..<index, 0) } // ]

        while true {
            try skipValue()
            count += 1
            skipWhitespace()
            if consume(0x5D) { break }
            try expect(0x2C) // ,
            skipWhitespace()
        }
        return (lowerBound..<index, count)
    }

    func decode<T: Decodable>(_ type: T.Type, from range: Range<Int>) throws -> T {
        guard !range.isEmpty else { throw invalid("Cannot decode an empty JSON value") }
        // JSONDecoder is synchronous. A no-copy Data view keeps peak allocation
        // proportional to one decoded item instead of the whole backup.
        return try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else {
                throw invalid("Cannot access backup bytes")
            }
            let slice = Data(
                bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress).advanced(by: range.lowerBound),
                count: range.count,
                deallocator: .none
            )
            return try decoder.decode(type, from: slice)
        }
    }

    private mutating func decodeString() throws -> String {
        let contents = try scanString()
        // scanString returns the bytes between the quotes; JSONDecoder expects
        // the complete quoted JSON string.
        return try decode(String.self, from: (contents.lowerBound - 1)..<index)
    }

    @discardableResult
    private mutating func scanString() throws -> Range<Int> {
        try expect(0x22) // "
        let lowerBound = index
        while index < limit {
            let byte = data[index]
            if byte == 0x22 {
                let upperBound = index
                index += 1
                try validateUTF8(lowerBound..<upperBound)
                return lowerBound..<upperBound
            }
            if byte == 0x5C { // backslash
                index += 1
                guard index < limit else { throw invalid("Unterminated string escape") }
                let escape = data[index]
                index += 1
                if escape == 0x75 { // u
                    for _ in 0..<4 {
                        guard index < limit, isHexDigit(data[index]) else {
                            throw invalid("Invalid Unicode escape")
                        }
                        index += 1
                    }
                } else if !"\"\\/bfnrt".utf8.contains(escape) {
                    throw invalid("Invalid string escape")
                }
            } else {
                guard byte >= 0x20 else { throw invalid("Unescaped control character in string") }
                index += 1
            }
        }
        throw invalid("Unterminated string")
    }

    private func validateUTF8(_ range: Range<Int>) throws {
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            let first = data[cursor]
            if first < 0x80 {
                cursor += 1
                continue
            }

            let continuationCount: Int
            if first >= 0xC2 && first <= 0xDF {
                continuationCount = 1
            } else if first >= 0xE0 && first <= 0xEF {
                continuationCount = 2
            } else if first >= 0xF0 && first <= 0xF4 {
                continuationCount = 3
            } else {
                throw invalid("Invalid UTF-8 in string")
            }

            guard cursor + continuationCount < range.upperBound else {
                throw invalid("Truncated UTF-8 in string")
            }
            for offset in 1...continuationCount {
                let byte = data[cursor + offset]
                guard byte >= 0x80 && byte <= 0xBF else {
                    throw invalid("Invalid UTF-8 continuation byte")
                }
            }
            if first == 0xE0 { guard data[cursor + 1] >= 0xA0 else { throw invalid("Overlong UTF-8 sequence") } }
            if first == 0xED { guard data[cursor + 1] <= 0x9F else { throw invalid("Invalid UTF-8 surrogate") } }
            if first == 0xF0 { guard data[cursor + 1] >= 0x90 else { throw invalid("Overlong UTF-8 sequence") } }
            if first == 0xF4 { guard data[cursor + 1] <= 0x8F else { throw invalid("UTF-8 code point out of range") } }
            cursor += continuationCount + 1
        }
    }

    fileprivate mutating func skipValue(depth: Int = 0) throws {
        guard depth <= 512 else { throw invalid("JSON nesting is too deep") }
        skipWhitespace()
        guard index < limit else { throw invalid("Expected a JSON value") }

        switch data[index] {
        case 0x7B: // {
            index += 1
            skipWhitespace()
            if consume(0x7D) { return }
            while true {
                _ = try scanString()
                skipWhitespace()
                try expect(0x3A)
                try skipValue(depth: depth + 1)
                skipWhitespace()
                if consume(0x7D) { return }
                try expect(0x2C)
                skipWhitespace()
            }
        case 0x5B: // [
            index += 1
            skipWhitespace()
            if consume(0x5D) { return }
            while true {
                try skipValue(depth: depth + 1)
                skipWhitespace()
                if consume(0x5D) { return }
                try expect(0x2C)
                skipWhitespace()
            }
        case 0x22:
            _ = try scanString()
        case 0x74:
            _ = consumeLiteral("true")
        case 0x66:
            _ = consumeLiteral("false")
        case 0x6E:
            _ = consumeLiteral("null")
        default:
            try scanNumber()
        }
    }

    private mutating func scanNumber() throws {
        if consume(0x2D) { /* - */ }
        guard index < limit else { throw invalid("Truncated number") }

        if consume(0x30) { // 0
            if index < limit, data[index] >= 0x30 && data[index] <= 0x39 {
                throw invalid("Leading zero in number")
            }
        } else {
            guard data[index] >= 0x31 && data[index] <= 0x39 else {
                throw invalid("Expected a JSON value")
            }
            while index < limit, data[index] >= 0x30 && data[index] <= 0x39 { index += 1 }
        }

        if consume(0x2E) { // .
            guard index < limit, data[index] >= 0x30 && data[index] <= 0x39 else {
                throw invalid("Missing fractional digits")
            }
            while index < limit, data[index] >= 0x30 && data[index] <= 0x39 { index += 1 }
        }

        if consume(0x65) || consume(0x45) { // e / E
            _ = consume(0x2B) || consume(0x2D)
            guard index < limit, data[index] >= 0x30 && data[index] <= 0x39 else {
                throw invalid("Missing exponent digits")
            }
            while index < limit, data[index] >= 0x30 && data[index] <= 0x39 { index += 1 }
        }
    }

    private mutating func consumeLiteral(_ literal: String) -> Bool {
        let bytes = Array(literal.utf8)
        guard index + bytes.count <= limit,
              (0..<bytes.count).allSatisfy({ data[index + $0] == bytes[$0] }) else {
            return false
        }
        index += bytes.count
        return true
    }

    fileprivate mutating func skipWhitespace() {
        while index < limit, data[index] == 0x20 || data[index] == 0x09 || data[index] == 0x0A || data[index] == 0x0D {
            index += 1
        }
    }

    @discardableResult
    fileprivate mutating func consume(_ byte: UInt8) -> Bool {
        guard index < limit, data[index] == byte else { return false }
        index += 1
        return true
    }

    fileprivate mutating func expect(_ byte: UInt8) throws {
        guard consume(byte) else { throw invalid("Expected byte \(byte)") }
    }

    private func isHexDigit(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }

    private func invalid(_ reason: String) -> LibraryBackupParseError {
        .invalidJSON(offset: index, reason: reason)
    }
}

private struct LibraryBackupJSONArrayIterator {
    let data: Data
    let bounds: Range<Int>
    private var parser: LibraryBackupJSONParser
    private var isFinished = false

    init(data: Data, bounds: Range<Int>) {
        self.data = data
        self.bounds = bounds
        self.parser = LibraryBackupJSONParser(data: data, index: bounds.lowerBound, limit: bounds.upperBound)
    }

    mutating func nextRange() throws -> Range<Int>? {
        guard !isFinished else { return nil }
        parser.skipWhitespace()
        if parser.consume(0x5D) { // ]
            isFinished = true
            return nil
        }

        let lowerBound = parser.index
        try parser.skipValue()
        let upperBound = parser.index
        parser.skipWhitespace()
        if parser.consume(0x5D) {
            isFinished = true
        } else {
            try parser.expect(0x2C) // ,
            parser.skipWhitespace()
        }
        return lowerBound..<upperBound
    }
}

struct MediaItemData: Codable, Sendable {
    let id: String
    let title: String
    let type: String
    let state: String
    let dateAdded: Date
    let taste: String?
    let watchedEpisodeIDs: [String]?
    /// Most recent interaction (watch/taste/state change) — preserved across restores.
    let lastInteractionDate: Date?
    /// When the item's state last changed (e.g. Completed date for movies).
    /// Preserved so imports don't stamp every Completed movie to today.
    var lastStateChangeDate: Date?
    /// Maps watched-episode uniqueID → its last watched date, so restores keep
    /// the real "recently watched" ordering instead of resetting to import time.
    let watchedEpisodeDates: [String: Date]?
    /// Per-season taste overrides (seasonNumber → "Love"/"Like"/"Dislike").
    /// Optional so older backups without season likes still decode cleanly.
    let seasonTasteOverrides: [Int: String]?

    // Scalar metadata — carried so a restore doesn't force a full re-fetch.
    let posterURL: String?
    let overview: String?
    let backdropURL: String?
    let releaseDate: Date?
    let lastUpdated: Date?
    let titleLogoURL: String?
    let themeColorHex: String?
    let cachedRuntime: Int?
    let cachedEpisodeRuntime: Int?
    let cachedWatchedEpisodeCount: Int?
    let remainingEpisodesCount: Int?
    let cachedLanguage: String?
    let cachedNetwork: String?
    let cachedNetworkLogoPath: String?
    let mood: String?
}

extension MediaItemData {
    static func canonicalMediaType(for rawValue: String, id: String) -> MediaType {
        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if normalized == "tv" || normalized == "tv show" || normalized == "tvshow"
            || normalized == "series" || id.lowercased().hasPrefix("tv_") {
            return .tvShow
        }
        return .movie
    }

    static func canonicalID(_ id: String, type: MediaType) -> String {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let tmdbID = trimmedID.split(separator: "_").last.map(String.init) ?? trimmedID
        let prefix = type == .movie ? "movie" : "tv"
        return "\(prefix)_\(tmdbID)"
    }

    static func importKey(id: String, typeRawValue: String) -> String {
        let type = canonicalMediaType(for: typeRawValue, id: id)
        return "\(canonicalID(id, type: type))_\(type.rawValue)"
    }

    init(item: MediaItem, watchedIDs: [String]?, watchedDates: [String: Date]?) {
        var seasonTaste: [Int: String]? = nil
        if item.type == .tvShow, let tv = item.tvShowDetails {
            let overrides = tv.seasons.liveModels.compactMap { season -> (Int, String)? in
                guard let raw = season.tasteOverrideRaw, season.seasonNumber > 0 else { return nil }
                return (season.seasonNumber, raw)
            }
            if !overrides.isEmpty {
                seasonTaste = Dictionary(uniqueKeysWithValues: overrides)
            }
        }
        self.init(
            id: item.id,
            title: item.title,
            type: item.type?.rawValue ?? "Movie",
            state: item.state?.rawValue ?? "Wishlist",
            dateAdded: item.dateAdded ?? Date(),
            taste: item.tasteValue,
            watchedEpisodeIDs: watchedIDs,
            lastInteractionDate: item.lastInteractionDate,
            lastStateChangeDate: item.lastStateChangeDate,
            watchedEpisodeDates: watchedDates,
            seasonTasteOverrides: seasonTaste,
            posterURL: item.posterURL,
            overview: item.overview.isEmpty ? nil : item.overview,
            backdropURL: item.backdropURL,
            releaseDate: item.releaseDate,
            lastUpdated: item.lastUpdated,
            titleLogoURL: item.titleLogoURL,
            themeColorHex: item.themeColorHex,
            cachedRuntime: item.cachedRuntime,
            cachedEpisodeRuntime: item.cachedEpisodeRuntime,
            cachedWatchedEpisodeCount: item.cachedWatchedEpisodeCount,
            remainingEpisodesCount: item.remainingEpisodesCount,
            cachedLanguage: item.cachedLanguage,
            cachedNetwork: item.cachedNetwork,
            cachedNetworkLogoPath: item.cachedNetworkLogoPath,
            mood: item.mood
        )
    }

    /// Applies the scalar metadata carried in this backup onto a MediaItem (restore path).
    func applyMetadata(to item: MediaItem, preserveLastUpdated: Bool = false) {
        if let posterURL, !posterURL.isEmpty { item.posterURL = posterURL }
        if let overview, !overview.isEmpty { item.overview = overview }
        if let backdropURL, !backdropURL.isEmpty { item.backdropURL = backdropURL }
        if let releaseDate { item.releaseDate = releaseDate }
        if preserveLastUpdated, let lastUpdated { item.lastUpdated = lastUpdated }
        if let titleLogoURL, !titleLogoURL.isEmpty { item.titleLogoURL = titleLogoURL }
        if let themeColorHex, !themeColorHex.isEmpty { item.themeColorHex = themeColorHex }
        if let cachedRuntime { item.cachedRuntime = cachedRuntime }
        if let cachedEpisodeRuntime { item.cachedEpisodeRuntime = cachedEpisodeRuntime }
        if let cachedWatchedEpisodeCount { item.cachedWatchedEpisodeCount = cachedWatchedEpisodeCount }
        if let remainingEpisodesCount { item.remainingEpisodesCount = remainingEpisodesCount }
        if let cachedLanguage, !cachedLanguage.isEmpty { item.cachedLanguage = cachedLanguage }
        if let cachedNetwork, !cachedNetwork.isEmpty { item.cachedNetwork = cachedNetwork }
        if let cachedNetworkLogoPath, !cachedNetworkLogoPath.isEmpty { item.cachedNetworkLogoPath = cachedNetworkLogoPath }
        if let mood, !mood.isEmpty { item.mood = mood }
    }

    /// Restores per-season taste overrides onto the item's seasons. Creates a
    /// season row if needed so the override isn't lost before a refresh attaches it.
    func applySeasonTasteOverrides(to item: MediaItem, in context: ModelContext, mergeOnlyIfEmpty: Bool = false) {
        guard let overrides = seasonTasteOverrides, !overrides.isEmpty,
              item.type == .tvShow,
              let tmdbID = Int(item.id.split(separator: "_").last ?? "") else { return }

        for (seasonNumber, tasteRaw) in overrides where seasonNumber > 0 {
            let seasonUniqueID = "\(tmdbID)_\(seasonNumber)"
            let sDescriptor = FetchDescriptor<TVSeason>(predicate: #Predicate { $0.uniqueID == seasonUniqueID })
            let season = (try? context.fetch(sDescriptor).first) ?? TVSeason(seasonNumber: seasonNumber, name: "Season \(seasonNumber)", episodeCount: 0, airDate: nil)

            if season.modelContext == nil {
                season.uniqueID = seasonUniqueID
                season.showID = tmdbID
                if let tv = item.tvShowDetails { season.tvShowDetails = tv }
                context.insert(season)
            }
            if mergeOnlyIfEmpty, season.tasteOverrideRaw != nil { continue }
            season.tasteOverrideRaw = tasteRaw
        }
    }
}

struct CollectionBackupData: Codable, Sendable {
    let id: UUID
    let name: String
    let systemImage: String
    let notes: String?
    let isPinned: Bool
    let completedItemIDs: [String]
    let smartRulesData: Data?
    let itemIDs: [String]?
}

extension UTType {
    /// Compressed MediaTracker backup (`.mtbackup`).
    static var mediaTrackerBackup: UTType { UTType(filenameExtension: "mtbackup") ?? .data }
}

struct JSONFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.mediaTrackerBackup] }
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

enum LibraryBackupBuilder {
    static func build(items: [MediaItem], context: ModelContext) -> LibraryBackup {
        let exportItems = items.map { item -> MediaItemData in
            var watchedIDs: [String]? = nil
            var watchedDates: [String: Date]? = nil
            if item.type == .tvShow, let tv = item.tvShowDetails {
                let watchedEps = tv.seasons
                    .liveModels
                    .flatMap { $0.episodes.liveModels }
                    .filter { $0.isWatched }
                watchedIDs = watchedEps.map { $0.uniqueID ?? "" }
                watchedDates = Dictionary(uniqueKeysWithValues: watchedEps.compactMap { ep in
                    ep.uniqueID.flatMap { ($0, ep.lastWatchedDate ?? Date()) }
                })
            }
            return MediaItemData(item: item, watchedIDs: watchedIDs, watchedDates: watchedDates)
        }

        var collectionBackup: [CollectionBackupData]? = nil
        let collectionsDescriptor = FetchDescriptor<MediaCollection>()
        if let collections = try? context.fetch(collectionsDescriptor) {
            collectionBackup = collections.map { col in
                let itemIDs: [String]? = col.isSmart ? nil : col.items.compactMap { $0.modelContext != nil ? $0.id : nil }
                return CollectionBackupData(
                    id: col.id,
                    name: col.name,
                    systemImage: col.systemImage,
                    notes: col.notes,
                    isPinned: col.isPinned,
                    completedItemIDs: col.completedItemIDs,
                    smartRulesData: col.smartRulesData,
                    itemIDs: itemIDs
                )
            }
        }

        // The watch ledger is what makes rewatch history and Year in Review
        // restorable. It is a few hundred KB even for a large library.
        var exportCycles: [WatchCycleBackupData]? = nil
        var exportEvents: [WatchEventBackupData]? = nil
        if let cycles = try? context.fetch(FetchDescriptor<WatchCycle>()), !cycles.isEmpty {
            exportCycles = cycles.map { cycle in
                WatchCycleBackupData(
                    id: cycle.id,
                    mediaID: cycle.mediaID,
                    kindRaw: cycle.kindRaw,
                    startedAt: cycle.startedAt,
                    completedAt: cycle.completedAt,
                    stateRaw: cycle.stateRaw,
                    isBackfilled: cycle.isBackfilled,
                    isRewatch: cycle.isRewatch,
                    isComplete: cycle.isComplete,
                    scopeEpisodeIDs: cycle.scopeEpisodeIDs,
                    stateChangedAt: cycle.stateChangedAt
                )
            }
        }
        if let events = try? context.fetch(FetchDescriptor<WatchEvent>()), !events.isEmpty {
            exportEvents = events.map { event in
                WatchEventBackupData(
                    id: event.id,
                    cycleID: event.cycleID,
                    mediaID: event.mediaID,
                    episodeID: event.episodeID,
                    watchedAt: event.watchedAt,
                    sourceRaw: event.sourceRaw,
                    timezoneIdentifier: event.timezoneIdentifier,
                    runtimeMinutes: event.runtimeMinutes,
                    voidedAt: event.voidedAt,
                    deduplicationKey: event.deduplicationKey,
                    isBackfilled: event.isBackfilled
                )
            }
        }
        return LibraryBackup(
            items: exportItems,
            collections: collectionBackup,
            watchCycles: exportCycles,
            watchEvents: exportEvents
        )
    }

    static func encode(_ backup: LibraryBackup, prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        // ISO-8601 keeps the file readable and immune to the reference-date/epoch
        // ambiguity that version 1 had.
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(backup)
    }

    /// Compact JSON inside the checksummed LZFSE archive.
    static func encodeArchive(_ backup: LibraryBackup) throws -> Data {
        let payload = try encode(backup, prettyPrinted: false)
        return try BackupArchive.encode(
            payload: payload,
            itemCount: backup.items.count,
            collectionCount: backup.collections?.count ?? 0,
            cycleCount: backup.watchCycles?.count ?? 0,
            eventCount: backup.watchEvents?.count ?? 0
        )
    }
}

@MainActor
class LibraryImportExportService {
    static let shared = LibraryImportExportService()
    private init() {}

    func prepareExportData(items: [MediaItem], context: ModelContext) -> Data? {
        let backup = LibraryBackupBuilder.build(items: items, context: context)
        return try? LibraryBackupBuilder.encodeArchive(backup)
    }

    @discardableResult
    func automatedBackup(archiveData: Data) async -> Bool {
        await FileIOActor.shared.run {
            let fm = FileManager.default
            let backupDir = (try? StoreLocation.autoBackupDirectory()) ?? URL.applicationSupportDirectory.appendingPathComponent("AutoBackups")

            do {
                if !fm.fileExists(atPath: backupDir.path) {
                    try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
                }

                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
                let fileName = "MediaTracker_Auto_\(formatter.string(from: Date())).mtbackup"
                let fileURL = backupDir.appendingPathComponent(fileName)

                try archiveData.write(to: fileURL, options: .atomic)
                AppLogger.info("✅ Automated backup saved to \(fileName)", logger: AppLogger.data)

                let files = try fm.contentsOfDirectory(at: backupDir, includingPropertiesForKeys: [.creationDateKey])
                var fileInfos = files.compactMap { url -> (URL, Date)? in
                    guard ["json", "mtbackup"].contains(url.pathExtension),
                          let attrs = try? fm.attributesOfItem(atPath: url.path),
                          let creationDate = attrs[.creationDate] as? Date else { return nil }
                    return (url, creationDate)
                }

                if fileInfos.count > 5 {
                    fileInfos.sort { $0.1 < $1.1 }
                    let itemsToRemove = fileInfos.prefix(fileInfos.count - 5)
                    for item in itemsToRemove {
                        try? fm.removeItem(at: item.0)
                        AppLogger.info("🗑️ Removed old automated backup: \(item.0.lastPathComponent)", logger: AppLogger.data)
                    }
                }
                return true

            } catch {
                await MainActor.run { AppErrorState.shared.surfaceError("Backup failed: \(error.localizedDescription)") }
                return false
            }
        }
    }

    /// Returns the number of auto-backups and the date of the most recent one.
    static func autoBackupInfo() -> (count: Int, lastDate: Date?) {
        let backupDir = (try? StoreLocation.autoBackupDirectory()) ?? URL.applicationSupportDirectory.appendingPathComponent("AutoBackups")
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: backupDir, includingPropertiesForKeys: [.creationDateKey]),
              !files.isEmpty else {
            return (0, nil)
        }
        let infos = files.compactMap { url -> (URL, Date)? in
            guard ["json", "mtbackup"].contains(url.pathExtension),
                  let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let creationDate = attrs[.creationDate] as? Date else { return nil }
            return (url, creationDate)
        }
        let lastDate = infos.map(\.1).max()
        return (infos.count, lastDate)
    }
}
