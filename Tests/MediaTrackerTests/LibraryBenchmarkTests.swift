import XCTest
import SwiftData
@testable import MediaTracker

@MainActor
final class LibraryBenchmarkTests: MTTestCase {
    func testOptInLibraryBenchmarkMatrix() async throws {
        guard ProcessInfo.processInfo.environment["MEDIATRACKER_BENCH"] == "1" else {
            throw XCTSkip("Set MEDIATRACKER_BENCH=1 to run the on-disk benchmark matrix")
        }

        let stress = ProcessInfo.processInfo.environment["MEDIATRACKER_BENCH_STRESS"] == "1"
        let sizes = stress ? [100, 2_050, 10_000, 50_000] : [100, 2_050, 10_000]
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaTrackerBenchmarks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for size in sizes {
            let directory = root.appendingPathComponent(String(size), isDirectory: true)
            let container = try LibraryBenchmarkFixtures.makeStore(titleCount: size, directory: directory)
            let actor = MediaFilterActor(modelContainer: container)

            _ = try await actor.filterAndSort(
                category: .all, searchText: "", sortOrder: .alphabetical, network: [], language: [],
                    libraryVersion: 1, payloadVersion: 1
            )
            _ = try await actor.filterAndSort(
                category: .all, searchText: "rare needle", sortOrder: .alphabetical, network: [], language: [],
                    libraryVersion: 1, payloadVersion: 1
            )
            _ = try await actor.filterAndSort(
                category: .home, searchText: "", sortOrder: .alphabetical, network: [], language: []
            )

            let browse = try await measure(times: 5) {
                _ = try await actor.filterAndSort(
                    category: .all, searchText: "", sortOrder: .alphabetical, network: [], language: [],
                    libraryVersion: 1, payloadVersion: 1
                )
            }
            let search = try await measure(times: 5) {
                _ = try await actor.filterAndSort(
                    category: .all, searchText: "rare needle", sortOrder: .alphabetical, network: [], language: [],
                    libraryVersion: 1, payloadVersion: 1
                )
            }
            let facets = try await measure(times: 5) {
                _ = try await actor.filterAndSort(
                    category: .all,
                    searchText: "",
                    sortOrder: .alphabetical,
                    network: ["Example Network"],
                    language: ["en"],
                    genre: ["Drama"],
                    libraryVersion: 1,
                    payloadVersion: 1
                )
            }

            let home = try await measure(times: 5) {
                _ = try await actor.filterAndSort(
                    category: .home, searchText: "", sortOrder: .alphabetical, network: [], language: []
                )
            }

            print(String(
                format: "BENCH titles=%d browseMedianMs=%.1f browseP95Ms=%.1f searchMedianMs=%.1f searchP95Ms=%.1f facetsMedianMs=%.1f facetsP95Ms=%.1f homeMedianMs=%.1f homeP95Ms=%.1f",
                size, browse.median, browse.p95, search.median, search.p95, facets.median, facets.p95, home.median, home.p95
            ))
            withExtendedLifetime(container) {}
        }
    }

    private func measure(
        times: Int,
        operation: () async throws -> Void
    ) async throws -> (median: Double, p95: Double) {
        var samples: [Double] = []
        samples.reserveCapacity(times)
        for _ in 0..<times {
            let clock = ContinuousClock()
            let start = clock.now
            try await operation()
            samples.append(Double(start.duration(to: clock.now).components.attoseconds) / 1_000_000_000_000_000)
        }
        samples.sort()
        let median = samples[samples.count / 2]
        let p95 = samples[min(samples.count - 1, Int(ceil(Double(samples.count) * 0.95)) - 1)]
        return (median, p95)
    }
}
