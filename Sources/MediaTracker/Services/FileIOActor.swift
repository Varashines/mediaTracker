import Foundation

actor FileIOActor {
    static let shared = FileIOActor()
    private var activeCount = 0
    private let maxConcurrent = 6
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }
    private var waiters: [Waiter] = []

    func run<T: Sendable>(_ work: @Sendable @escaping () async throws -> T) async rethrows -> T {
        // Cancellation only removes a queued waiter; it cannot propagate through
        // this rethrows API without changing every nonthrowing call site.
        while activeCount >= maxConcurrent {
            if Task.isCancelled { break }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            } onCancel: {
                Task { await self.removeWaiter(id: waiterID) }
            }
        }

        activeCount += 1
        defer {
            activeCount -= 1
            resumeNextWaiter()
        }

        return try await work()
    }

    private func removeWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume()
    }

    private func resumeNextWaiter() {
        guard activeCount < maxConcurrent, !waiters.isEmpty else { return }
        let waiter = waiters.removeFirst()
        waiter.continuation.resume()
    }
}
