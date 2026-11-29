import XCTest
@testable import MediaTracker

@MainActor
final class FileIOActorTests: XCTestCase {
    private actor ConcurrencyProbe {
        private(set) var active = 0
        private(set) var maximum = 0

        func run() async throws {
            active += 1
            maximum = max(maximum, active)
            try await Task.sleep(nanoseconds: 20_000_000)
            active -= 1
        }
    }

    func testLimiterNeverExceedsConfiguredConcurrency() async throws {
        let limiter = FileIOActor()
        let probe = ConcurrencyProbe()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try? await limiter.run {
                        try await probe.run()
                    }
                }
            }
        }

        let maximum = await probe.maximum
        XCTAssertGreaterThan(maximum, 1)
        XCTAssertLessThanOrEqual(maximum, 6)
    }
}
