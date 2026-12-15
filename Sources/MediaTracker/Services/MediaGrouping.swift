import Foundation
import SwiftData

extension MediaFilterActor {
    /// The bucket an item belongs to for the selected grouping.
    ///
    /// Kept separate from `groupDisplayMetadata` so a grouped pass can build the
    /// display metadata once and reuse it: the key needs `MediaItem` fields that
    /// the thumbnail projection deliberately does not carry (the language, for
    /// one), while everything else is already in the metadata.
    func groupingKey(for item: MediaItem, groupBy: GroupBy) -> String {
        switch groupBy {
        case .genre: return item.cachedGenres.first ?? "Uncategorized"
        case .language: return LanguageUtils.languageName(for: item.cachedLanguage)
        case .network:
            if let rawNetwork = item.cachedNetwork {
                return rawNetwork.commaSeparatedValues.first ?? "Unknown"
            }
            return "Unknown"
        case .year: return item.releaseDate.flatMap { Calendar.current.dateComponents([.year], from: $0).year.map { String($0) } } ?? "Unknown"
        case .category: return item.stateValue
        case .watchProvider: return item.cachedWatchProviders.first ?? "None"
        case .dayOfWeek:
            guard let releaseDate = item.releaseDate else { return "Unknown" }
            return DateUtils.weekdayDisplayString(for: releaseDate)
        case .none: return ""
        }
    }

    /// Buckets already-built display metadata, preserving the incoming order
    /// within each group. `keys` must be parallel to `metadata`.
    func groupDisplayMetadata(
        _ metadata: [MediaThumbnailMetadata],
        keys: [String],
        groupBy: GroupBy
    ) -> [(String, [MediaThumbnailMetadata])] {
        guard groupBy != .none, metadata.count == keys.count else { return [] }

        var buckets: [String: [MediaThumbnailMetadata]] = [:]
        buckets.reserveCapacity(min(metadata.count, 64))
        for (key, meta) in zip(keys, metadata) {
            buckets[key, default: []].append(meta)
        }

        let grouped = Array(buckets)

        if groupBy == .dayOfWeek {
            return grouped.sorted { lhs, rhs in
                let lhsDate = DateUtils.weekdayDisplayDate(for: lhs.0)
                let rhsDate = DateUtils.weekdayDisplayDate(for: rhs.0)
                if lhsDate == rhsDate { return lhs.0 < rhs.0 }
                return lhsDate < rhsDate
            }
        }

        return grouped.sorted { $0.0 < $1.0 }
    }
}
