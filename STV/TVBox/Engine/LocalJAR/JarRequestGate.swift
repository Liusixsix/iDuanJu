import Foundation

/// Prefer an explicit playback or detail over queued searches/speed probes.
/// Never interrupt a live JNI call just to make room for a new one.
actor JarRequestGate {
    private struct Waiter {
        let id: UUID
        let interactive: Bool
        let ready: CheckedContinuation<Void, Error>
    }

    private let capacity: Int
    private var free: Int
    private var queue = [Waiter]()
    private let waitMs: Int

    init(_ capacity: Int, waitMs: Int = 8_000) {
        self.capacity = capacity
        free = capacity
        self.waitMs = waitMs
    }

    /// A speculative warm-up must never queue behind work or take the last slot.
    func prepareIfIdle(_ operation: @escaping () async throws -> Void) async throws {
        guard free == capacity, free > 1 else { return }
        try await run(interactive: false, operation)
    }

    func run<T>(interactive: Bool, _ operation: @escaping () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if free > 0 { free -= 1 }
        else {
            let id = UUID()
            let timeout = interactive ? Task {
                try await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
                remove(id, error: SpiderTimeout("JAR 引擎正在处理其他站点，请稍后重试"))
            } : nil
            defer { timeout?.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.append(Waiter(id: id, interactive: interactive, ready: continuation))
                }
            } onCancel: {
                Task { await self.remove(id, error: CancellationError()) }
            }
        }
        defer {
            if queue.isEmpty { free += 1 }
            else { queue.remove(at: queue.firstIndex(where: \.interactive) ?? 0).ready.resume() }
        }
        try Task.checkCancellation()
        return try await operation()
    }

    private func remove(_ id: UUID, error: Error) {
        if let index = queue.firstIndex(where: { $0.id == id }) {
            queue.remove(at: index).ready.resume(throwing: error)
        }
    }
}
