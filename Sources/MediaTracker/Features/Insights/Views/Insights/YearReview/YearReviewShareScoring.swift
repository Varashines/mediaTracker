import Foundation

/// Ranking math for the Year in Review share card.
///
/// TV and films use separate scores because their viewing signals are
/// different. Raw scores are not comparable across the two groups, so the
/// combined "All" list is merged by within-category percentile.
enum YearReviewShareScoring {
    // MARK: - Category scores

    /// TV: weekly keeping-up (promptness + distinct weeks) and binges, with a
    /// soft completion credit for the latest watched season. Recency stays a
    /// small tiebreaker only.
    static func tvScore(pattern: YearTitleWatchPattern, cutoff: Date) -> Double {
        let episodes = max(1, pattern.episodeCount)
        let immediate = Double(pattern.immediateCount) / Double(episodes)
        let withinWeek = Double(pattern.withinWeekCount) / Double(episodes)
        let prompt = 0.4 * immediate + 0.6 * withinWeek
        let binge = min(Double(pattern.maxEpisodesInDay) / 6.0, 1)
        let weekly = min(Double(pattern.distinctWeeks) / 7.0, 1)
        let completion = min(max(pattern.completion, 0), 1)
        let completionCredit = 0.5 + 0.5 * completion
        let recency = recency(lastWatched: pattern.lastWatched, cutoff: cutoff)

        return 0.30 * min(prompt, 1)
            + 0.25 * binge
            + 0.30 * weekly
            + 0.05 * recency
            + 0.10 * completionCredit
    }

    /// Films: release-to-first-watch promptness with a small, capped repeat
    /// credit. Rewatches never carry a film; they only separate close calls.
    static func filmScore(releaseDate: Date?, firstWatched: Date?, watchDays: Int) -> Double {
        guard let releaseDate, let firstWatched else { return 0 }
        let calendar = Calendar.current
        let lag = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: releaseDate),
            to: calendar.startOfDay(for: firstWatched)
        ).day ?? 0

        let prompt: Double
        switch lag {
        case ...0: prompt = 1.00
        case 1: prompt = 0.98
        case 2: prompt = 0.96
        case 3: prompt = 0.94
        case 4...7: prompt = 0.85
        case 8...14: prompt = 0.65
        case 15...30: prompt = 0.45
        case 31...60: prompt = 0.25
        default: prompt = 0.10
        }

        let repeatCredit = min(Double(max(0, watchDays)) / 2.0, 1)
        return 0.90 * prompt + 0.10 * repeatCredit
    }

    // MARK: - Merge

    /// Percentile of a zero-based rank: first = 1, last = 0.
    static func percentile(index: Int, count: Int) -> Double {
        guard count > 1 else { return 1 }
        return 1.0 - Double(index) / Double(count - 1)
    }

    /// Merge two already-ranked category lists. Taste stays primary; within a
    /// taste tier the higher within-category percentile wins.
    static func merged(series: [YearWatchedTitle], films: [YearWatchedTitle]) -> [YearWatchedTitle] {
        var entries: [(title: YearWatchedTitle, taste: Int, percentile: Double)] = []
        entries.reserveCapacity(series.count + films.count)

        for (index, title) in series.enumerated() {
            entries.append((title, tasteRank(title.tasteValue), percentile(index: index, count: series.count)))
        }
        for (index, title) in films.enumerated() {
            entries.append((title, tasteRank(title.tasteValue), percentile(index: index, count: films.count)))
        }

        entries.sort { lhs, rhs in
            if lhs.taste != rhs.taste { return lhs.taste < rhs.taste }
            if lhs.percentile != rhs.percentile { return lhs.percentile > rhs.percentile }
            return lhs.title.title.localizedCaseInsensitiveCompare(rhs.title.title) == .orderedAscending
        }
        return entries.map(\.title)
    }

    /// Take the top `limit` while keeping at least `minPerType` of each media
    /// type. The result preserves the merged order.
    static func balancedSelection(
        from candidates: [YearWatchedTitle],
        limit: Int,
        minPerType: Int = 4
    ) -> [YearWatchedTitle] {
        guard limit > 0, !candidates.isEmpty else { return [] }
        var selected = Array(candidates.prefix(limit))
        guard selected.count == limit else { return selected }

        for type in [MediaType.tvShow, .movie] {
            while selected.filter({ $0.type == type }).count < minPerType {
                guard let replacement = candidates.first(where: { candidate in
                    candidate.type == type && !selected.contains(where: { $0.id == candidate.id })
                }) else { break }
                guard let removeIndex = selected.lastIndex(where: { $0.type != type }) else { break }
                selected.remove(at: removeIndex)
                selected.append(replacement)
            }
        }

        let order = Dictionary(uniqueKeysWithValues: candidates.enumerated().map { ($0.element.id, $0.offset) })
        return selected.sorted { (order[$0.id] ?? 0) < (order[$1.id] ?? 0) }
    }

    // MARK: - Helpers

    private static func tasteRank(_ taste: String) -> Int {
        switch taste {
        case "Love", "Loved": return 0
        case "Like", "Liked": return 1
        default: return 2
        }
    }

    private static func recency(lastWatched: Date, cutoff: Date) -> Double {
        let days = max(0, Calendar.current.dateComponents([.day], from: lastWatched, to: cutoff).day ?? 365)
        return 1.0 / (1.0 + Double(days) / 120.0)
    }
}
