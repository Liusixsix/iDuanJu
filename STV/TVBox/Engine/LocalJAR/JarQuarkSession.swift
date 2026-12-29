import Foundation

/// Invalidation tokens only. No cookies, account IDs or login grants are copied
/// between spiders. Both the TVBox cache and the app's outer catalog must refresh.
enum JarQuarkSession {
    private static let lock = NSLock()
    private static var revisions = [String: UInt64]()
    private static var catalog = [String: Set<String>]()

    static func revision(for repoID: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return revisions[repoID, default: 0]
    }

    static func track(_ series: String, in repoID: String) {
        lock.lock()
        catalog[repoID, default: []].insert(series)
        lock.unlock()
    }

    static func invalidate(_ repoID: String) {
        lock.lock()
        revisions[repoID, default: 0] &+= 1
        let previous = catalog.removeValue(forKey: repoID)
        lock.unlock()
        guard let previous else { return }
        Task { @MainActor in
            for key in previous { Catalog.invalidate(seriesID: key) }
        }
    }
}
