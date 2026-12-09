import Foundation
import MLX

/// Serializes MLX GPU workloads across diffusion, lip sync, and 4K upscaling so at most one heavy MLX pass
/// allocates Metal memory at a time. Before granting the gate to non-diffusion workloads, idle resident diffusion
/// weights are evicted and MLX's Metal buffer cache is cleared.
actor MLXGPUGate {
    static let shared = MLXGPUGate()

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var locked = false
    private var waiters: [Waiter] = []
    private var evictDiffusionHandler: (@Sendable () async -> Void)?

    /// Registers the runtime callback that unloads idle resident diffusion models when another workload needs the GPU.
    func setDiffusionEvictor(_ handler: (@Sendable () async -> Void)?) {
        evictDiffusionHandler = handler
    }

    var isLocked: Bool { locked }

    /// Acquires exclusive MLX GPU access for `body`, preserving the caller's actor isolation.
    /// Cancels cleanly while waiting in queue and always releases the lock on return, throw, or cancellation.
    func withLock<T>(
        isolation: isolated (any Actor)? = #isolation,
        evictingDiffusion: Bool = false,
        _ body: () async throws -> T
    ) async throws -> T {
        try await acquireAndPrepare(evictingDiffusion: evictingDiffusion)
        do {
            let result = try await body()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    private func acquireAndPrepare(evictingDiffusion: Bool) async throws {
        try await acquire()
        if evictingDiffusion {
            if let evict = evictDiffusionHandler {
                await evict()
            }
            MLX.Memory.clearCache()
        }
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !locked {
            locked = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if !locked {
                    locked = true
                    continuation.resume()
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        locked = false
    }
}
