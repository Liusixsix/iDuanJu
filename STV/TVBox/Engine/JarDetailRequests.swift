import Foundation

/// One group per running repository. Keep only mapped, playable details in
/// memory, never the raw plugin response, login data or resolved player URLs.
final class JarDetailRequests {
    private struct Key: Hashable {
        let site: String
        let video: String
        let revision: UInt64
    }

    private final class Request {
        var waiters: [UUID: CheckedContinuation<HGSeriesDetail, Error>] = [:]
        var task: Task<Void, Never>?
    }

    private let lock = NSLock()
    private let revision: () -> UInt64
    private let now: () -> TimeInterval
    private var recent: [(key: Key, detail: HGSeriesDetail, expires: TimeInterval)] = []
    private var requests: [Key: Request] = [:]
    private var invalidated = false

    init(revision: @escaping () -> UInt64, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.revision = revision
        self.now = now
    }

    var waiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.values.reduce(0) { $0 + $1.waiters.count }
    }

    func load(site: String, video: String, fetch: @escaping () async throws -> HGSeriesDetail) async throws -> HGSeriesDetail {
        let start = ProcessInfo.processInfo.systemUptime
        let key = Key(site: site, video: video, revision: revision())
        let id = UUID()
        let value: HGSeriesDetail = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Check cancellation under the same lock as removal, even if onCancel ran first.
                lock.lock()
                guard !invalidated, !Task.isCancelled else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let time = now()
                recent.removeAll { $0.expires <= time || $0.key.revision != key.revision }
                if let index = recent.firstIndex(where: { $0.key == key }) {
                    // Keep recently reopened films ahead of one-off selections.
                    // Moving an entry never extends its original expiry.
                    let hit = recent.remove(at: index)
                    recent.append(hit)
                    lock.unlock()
                    JarTiming.record(.detailCache, since: start)
                    continuation.resume(returning: hit.detail)
                    return
                }
                let request = requests[key] ?? Request()
                request.waiters[id] = continuation
                if request.task == nil {
                    requests[key] = request
                    request.task = Task { [self] in
                        do {
                            try Task.checkCancellation()
                            let response = try await fetch()
                            finish(key, request, .success(response))
                        } catch { finish(key, request, .failure(error)) }
                    }
                }
                lock.unlock()
            }
        } onCancel: {
            self.cancel(key, id)
        }
        try Task.checkCancellation()
        return value
    }

    // Skip oversized playlists without truncating the returned lines or changing their indices.
    private static func canKeep(_ detail: HGSeriesDetail) -> Bool {
        guard !detail.episodes.isEmpty, !detail.lines.isEmpty else { return false }
        var remaining = 1_048_576
        for line in detail.lines {
            remaining -= line.name.utf8.count
            for ep in line.episodes {
                guard let media = ep.media, !media.isEmpty else { return false }
                remaining -= 128 + ep.title.utf8.count + ep.vid.utf8.count + media.utf8.count
                if remaining < 0 { return false }
            }
        }
        return true
    }

    private func finish(_ key: Key, _ request: Request, _ result: Result<HGSeriesDetail, Error>) {
        // A scan during this very request can log the user in. Deliver the fresh
        // response to its readers without reusing it under either login state.
        let keep: HGSeriesDetail?
        if case .success(let detail) = result, Self.canKeep(detail), revision() == key.revision {
            keep = detail
        } else { keep = nil }
        lock.lock()
        // A cancelled worker can finish after a retry has already taken its place.
        guard requests[key] === request else { lock.unlock(); return }
        requests[key] = nil
        if let keep {
            if recent.count >= 8 { recent.removeFirst() }
            recent.append((key, keep, now() + 45))
        }
        lock.unlock()
        for waiter in request.waiters.values { waiter.resume(with: result) }
    }

    private func cancel(_ key: Key, _ id: UUID) {
        lock.lock()
        guard let request = requests[key], let waiter = request.waiters.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        let last = request.waiters.isEmpty
        if last { requests[key] = nil }
        lock.unlock()
        if last { request.task?.cancel() }
        waiter.resume(throwing: CancellationError())
    }

    func invalidate() {
        lock.lock()
        invalidated = true
        let old = requests
        requests.removeAll()
        recent.removeAll()
        lock.unlock()
        for request in old.values {
            request.task?.cancel()
            for waiter in request.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
    }
}
