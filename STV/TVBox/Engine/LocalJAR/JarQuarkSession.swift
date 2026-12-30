import Foundation

/// Invalidation tokens only. The vault handles account state separately.
/// Both the TVBox cache and the app's outer catalog must refresh.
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

    // A process-local revision guards running tasks. A separate opaque generation
    // prevents a previous account's disk pages from resurfacing after relaunch.
    private static func cacheKey(_ repoID: String) -> String {
        "tvbox.quark.pages." + LocalJarAuthorization.digest(repoID)
    }

    static func browseStamp(_ repoID: String) -> (revision: UInt64, generation: String) {
        lock.lock()
        defer { lock.unlock() }
        return (revisions[repoID, default: 0], UserDefaults.standard.string(forKey: cacheKey(repoID)) ?? "")
    }

    static func invalidate(_ repoID: String, accountChanged: Bool = true) {
        lock.lock()
        if accountChanged { UserDefaults.standard.set(UUID().uuidString, forKey: cacheKey(repoID)) }
        revisions[repoID, default: 0] &+= 1
        let previous = catalog.removeValue(forKey: repoID)
        lock.unlock()
        guard let previous else { return }
        Task { @MainActor in
            for key in previous { Catalog.invalidate(seriesID: key) }
        }
    }
}
