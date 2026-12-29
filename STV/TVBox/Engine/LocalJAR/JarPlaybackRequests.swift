import Foundation

/// One instance per running repository. Only concurrent callers share a resolve.
/// No playback address, headers or error survives a completed request here.
final class JarPlaybackRequests {
    struct Key: Hashable {
        let site: String
        let revision: UInt64
        let parser: String
        // The plugin receives opaque IDs. Distinct UTF-8 sequences must not
        // coalesce even if Swift considers them canonically equivalent.
        private let episode: Data
        private let flag: Data
        private let media: Data

        init(site: String, revision: UInt64, parser: String, vid: String, flag: String, id: String) {
            self.site = site
            self.revision = revision
            self.parser = parser
            episode = Data(vid.utf8)
            self.flag = Data(flag.utf8)
            media = Data(id.utf8)
        }
    }

    private final class Request {
        var readers: [UUID: CheckedContinuation<HGResolvedVideo, Error>] = [:]
        var worker: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var requests = [Key: Request]()
    private var invalidated = false

    var waiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.values.reduce(0) { $0 + $1.readers.count }
    }

    func load(_ key: Key, fetch: @escaping () async throws -> HGResolvedVideo) async throws -> HGResolvedVideo {
        let id = UUID()
        let value: HGResolvedVideo = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                // onCancel can run even before the continuation is registered.
                guard !invalidated, !Task.isCancelled else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let request = requests[key] ?? Request()
                request.readers[id] = continuation
                if request.worker == nil {
                    requests[key] = request
                    request.worker = Task { [self] in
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

    private func finish(_ key: Key, _ request: Request, _ result: Result<HGResolvedVideo, Error>) {
        lock.lock()
        // A cancelled native call may unwind after another tap started a new one.
        guard requests[key] === request else { lock.unlock(); return }
        requests[key] = nil
        lock.unlock()
        for reader in request.readers.values { reader.resume(with: result) }
    }

    private func cancel(_ key: Key, _ id: UUID) {
        lock.lock()
        guard let request = requests[key], let reader = request.readers.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        let last = request.readers.isEmpty
        if last { requests[key] = nil }
        lock.unlock()
        if last { request.worker?.cancel() }
        reader.resume(throwing: CancellationError())
    }

    func invalidate() {
        lock.lock()
        invalidated = true
        let old = requests
        requests.removeAll()
        lock.unlock()
        for request in old.values {
            request.worker?.cancel()
            for reader in request.readers.values { reader.resume(throwing: CancellationError()) }
        }
    }
}
