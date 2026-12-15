import Foundation

/// Chooses which of a show's seasons a refresh should fetch.
///
/// The weekly refresh used to fetch every season of every show. Season payloads
/// are cached for seven days — the same window as the returning-show refresh
/// policy — so the cache was usually expiring exactly when the show came due and
/// all seasons were refetched, even though only the newest can have changed.
/// Older seasons are effectively immutable; a forced (manual) refresh still
/// fetches everything.
enum SeasonRefreshScope {
    /// A recently ended season is still swept for corrections for this long.
    static let recentWindow: TimeInterval = 45 * .secondsInDay

    static func seasonsToFetch(
        from all: [TMDBSeasonBrief],
        existingSeasonNumbers: Set<Int>,
        force: Bool,
        now: Date = Date()
    ) -> [TMDBSeasonBrief] {
        guard !force else { return all }

        // First import (or a show whose seasons were never crawled): take
        // everything so no season is silently missing from the library.
        guard !existingSeasonNumbers.isEmpty else { return all }

        let newest = all
            .map(\.season_number)
            .filter { $0 > 0 }
            .max()

        return all.filter { season in
            if season.season_number == newest { return true }
            // Backfill a season the library has never stored (including specials).
            if !existingSeasonNumbers.contains(season.season_number) { return true }
            // Keep sweeping a season whose run ended recently for schedule corrections.
            // TMDB's show payload only carries a season's premiere (`air_date`), not its
            // finale, so estimate the finale from the episode count at a weekly cadence.
            // This catches long seasons that premiered months ago; the newest season is
            // already fetched unconditionally above.
            guard let raw = season.air_date,
                  let premiere = DateUtils.parseDate(raw),
                  premiere <= now else { return false }
            let estimatedFinale = premiere.addingTimeInterval(
                Double(max(season.episode_count - 1, 0)) * TimeInterval.days7
            )
            return estimatedFinale > now.addingTimeInterval(-recentWindow)
        }
    }
}
