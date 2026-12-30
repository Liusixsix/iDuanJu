import Foundation

/// Stable FIFO within each tier: detail/playback, other user requests, background work.
/// Never interrupt a live JNI call just to make room for a new one.
actor JarRequestGate {
    private struct Waiter {
        let id: UUID
        let interactive: Bool
        let priority: Bool
        let site: String?
        let ready: CheckedContinuation<Void, Error>
    }

    private let capacity: Int
    private var free: Int
    private var queue = [Waiter]()
    private var activeSites = Set<String>()
    private let waitMs: Int
    var waiterCount: Int { queue.count }
    var isIdle: Bool { free == capacity && queue.isEmpty }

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

    // A stale list is already usable. Give an immediate tap the serial spider
    // before starting a refresh. Even a detail cache hit counts as an intent.
    private var taps = [String: TimeInterval]()

    func noteTap(_ site: String) {
        let now = ProcessInfo.processInfo.systemUptime
        taps = taps.filter { now - $0.value < 10 }
        taps[site] = now
    }

    func allowsRefresh(_ site: String, since preview: TimeInterval) -> Bool {
        free > 0 && available(site) && !queue.contains { $0.site == site || $0.priority }
            && (taps[site] ?? -1) < preview
    }

    private func available(_ site: String?) -> Bool {
        guard let site else { return true }
        return !activeSites.contains(site)
    }

    func run<T>(interactive: Bool, priority: Bool = false, site: String? = nil,
                _ operation: @escaping () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        // A serial spider cannot use two slots. Keep the second one available
        // for a different site while requests for the first wait in priority order.
        if free > 0 && available(site) {
            free -= 1
            if let site { activeSites.insert(site) }
        }
        else {
            let id = UUID()
            // Preserve the existing wait limit when both global slots are busy.
            // A request waiting solely on its own spider used to be admitted
            // immediately and waited for the active call's native deadline.
            let timeout = interactive && free == 0 ? Task {
                try await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
                remove(id, error: SpiderTimeout("JAR 引擎正在处理其他站点，请稍后重试"))
            } : nil
            defer { timeout?.cancel() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.append(Waiter(id: id, interactive: interactive, priority: interactive && priority, site: site, ready: continuation))
                }
            } onCancel: {
                Task { await self.remove(id, error: CancellationError()) }
            }
        }
        defer {
            if let site { activeSites.remove(site) }
            let next = queue.firstIndex { $0.priority && available($0.site) }
                ?? queue.firstIndex { $0.interactive && available($0.site) }
                ?? queue.firstIndex { available($0.site) }
            if let next {
                let admitted = queue.remove(at: next)
                if let site = admitted.site { activeSites.insert(site) }
                admitted.ready.resume()
            } else { free += 1 }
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
