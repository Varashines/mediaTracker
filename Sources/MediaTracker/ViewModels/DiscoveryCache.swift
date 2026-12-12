import Foundation

@Observable @MainActor
class DiscoveryCache {
    var cachedNetworks: [DiscoveryNode] = []
    var cachedStudios: [DiscoveryNode] = []
    var cachedGenres: [DiscoveryNode] = []
    var cachedLanguages: [DiscoveryNode] = []
    var cachedBadges: [DiscoveryNode] = []
    var cachedProviders: [DiscoveryNode] = []
    /// The `fullRefreshToken` these lists were built for. Single-item ticks do
    /// not invalidate them; a full refresh does.
    var cachedToken: Int?
    var lastDiscoveryRefresh: Date?

    func purgeAll() {
        cachedNetworks = []
        cachedStudios = []
        cachedGenres = []
        cachedLanguages = []
        cachedBadges = []
        cachedProviders = []
        cachedToken = nil
        lastDiscoveryRefresh = nil
    }
}
