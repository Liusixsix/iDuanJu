import Foundation

/// One group per running repository. Share only the in-flight JAR response:
/// each caller still maps it to its own source id, including legacy aliases.
final class JarDetailRequests {
    private struct Key: Hashable {
        let site: String
        let video: String
    }

    private final class Request {
        var waiters: [UUID: CheckedContinuation<String, Error>] = [:]
        var task: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var requests: [Key: Request] = [:]
    private var invalidated = false

    var waiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.values.reduce(0) { $0 + $1.waiters.count }
    }

    func load(site: String, video: String, fetch: @escaping () async throws -> String) async throws -> String {
        let key = Key(site: site, video: video)
        let id = UUID()
        let value: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Check cancellation under the same lock as removal, even if onCancel ran first.
                lock.lock()
                guard !invalidated, !Task.isCancelled else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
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

    private func finish(_ key: Key, _ request: Request, _ result: Result<String, Error>) {
        lock.lock()
        // A cancelled worker can finish after a retry has already taken its place.
        guard requests[key] === request else { lock.unlock(); return }
        requests[key] = nil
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
        lock.unlock()
        for request in old.values {
            request.task?.cancel()
            for waiter in request.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
    }
}
