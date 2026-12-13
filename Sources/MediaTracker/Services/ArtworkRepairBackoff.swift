import Foundation

/// Remembers when the app last tried to repair a title's missing artwork.
///
/// `repairMissingArtwork` selects every title with no poster, but a title whose
/// artwork genuinely does not exist on TMDB stays that way. Without a record of
/// the attempt it was retried at launch and on every wake, forever — a handful of
/// forced requests per wake, and up to half a minute of retry backoff per title
/// when the Mac woke without a network.
///
/// The map is bounded: entries older than the retention window are dropped on
/// every write, so it can only hold titles that were attempted recently.
/// `UserDefaults` is documented as thread-safe; the unchecked conformance lets
/// the service and its tests pass the backoff across isolation boundaries.
struct ArtworkRepairBackoff: @unchecked Sendable {
    /// A title is retried once a week. Artwork can be added to TMDB at any time,
    /// so the attempt is not permanent — it is just no longer per wake.
    static let retryInterval: TimeInterval = .days7

    /// Entries older than this are pruned. Must be longer than `retryInterval`,
    /// otherwise an entry could be dropped and the title retried early.
    static let retention: TimeInterval = .days30

    static let defaultKey = "artworkRepairLastAttempt"

    private let defaults: UserDefaults
    private let key: String
    private let now: @Sendable () -> Date

    init(
        defaults: UserDefaults = .standard,
        key: String = ArtworkRepairBackoff.defaultKey,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.key = key
        self.now = now
    }

    func shouldAttempt(_ id: String, at date: Date? = nil) -> Bool {
        guard let last = attempts()[id] else { return true }
        return (date ?? now()).timeIntervalSince1970 - last >= Self.retryInterval
    }

    /// Records an attempt for every id in the batch. Call this for the titles
    /// actually fetched, not for every candidate, so a title skipped for lack of
    /// a network slot is picked up next time.
    func recordAttempt(for ids: [String], at date: Date? = nil) {
        guard !ids.isEmpty else { return }
        let stamp = (date ?? now()).timeIntervalSince1970
        var map = attempts()
        for id in ids { map[id] = stamp }
        map = map.filter { stamp - $0.value < Self.retention }
        defaults.set(map, forKey: key)
    }

    private func attempts() -> [String: Double] {
        (defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]
    }
}
