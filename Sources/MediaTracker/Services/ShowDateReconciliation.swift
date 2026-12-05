import Foundation

/// A single airing used when reconciling the show-level next-episode snapshot.
/// Dates are day-granular in practice; comparisons use the local start of day.
struct AiringEpisode: Equatable, Sendable {
    let date: Date
    let season: Int?
    let number: Int?
}

enum ShowDateReconciliation {
    /// An episode airing today still counts as upcoming. Providers send dates,
    /// not instants, so comparing exact timestamps would wrongly drop a
    /// same-day premiere.
    static func isCurrent(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        calendar.startOfDay(for: date) >= calendar.startOfDay(for: now)
    }

    /// One next-episode rule for the full refresh, the episode catalog, and tests.
    ///
    /// TMDB leads for Western shows; TVMaze leads for Thai shows, whose episode
    /// schedules are maintained there first. In both cases a past date is never
    /// accepted, and season 0 specials are ignored.
    static func resolveNextEpisode(
        tmdb: AiringEpisode?,
        tvmaze: AiringEpisode?,
        local: AiringEpisode?,
        preferTVMaze: Bool,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> AiringEpisode? {
        let candidates = preferTVMaze ? [tvmaze, tmdb, local] : [tmdb, tvmaze, local]
        return candidates.compactMap { $0 }.first { candidate in
            (candidate.season ?? 1) > 0 && isCurrent(candidate.date, now: now, calendar: calendar)
        }
    }

    /// Provider air dates are `yyyy-MM-dd`, so lexical ordering is chronological.
    /// Only non-empty strings are considered.
    static func earliestDayString(_ airDates: [String?]) -> String? {
        airDates.compactMap { raw -> String? in
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return nil }
            return trimmed
        }.min()
    }

    /// Replaces a stored premiere only when the episode-derived date disagrees by
    /// more than a week. A one-week drift is timezone/festival noise; a larger
    /// gap means the stored date came from an older provider snapshot.
    static func shouldReplacePremiere(
        existing: Date?,
        episodeDerived: Date,
        calendar: Calendar = .current
    ) -> Bool {
        guard let existing else { return true }
        let existingDay = calendar.startOfDay(for: existing)
        let derivedDay = calendar.startOfDay(for: episodeDerived)
        let difference = abs(calendar.dateComponents([.day], from: existingDay, to: derivedDay).day ?? 0)
        return difference > 7
    }
}
