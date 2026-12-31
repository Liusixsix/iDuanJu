import Foundation
import CryptoKit

/// Restoring a permission never loads a JAR. Ignore legacy defaults and
/// never infer execution permission from trust, a history row or a backup.
enum LocalJarAuthorization {
    private static let store = JarGrantStore(root: FileManager.default.urls(for: .applicationSupportDirectory,
        in: .userDomainMask)[0].appendingPathComponent("LocalJARGrants-v2", isDirectory: true)) { id in
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .localJarGrantInvalidated, object: id)
        }
    }

    static func digest(_ value: String) -> String {
        Bytes.hex(Array(SHA256.hash(data: Data(value.utf8))))
    }

    static func fingerprint(_ config: TVBoxConfig) -> String {
        func canonical(_ raw: String) -> String {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)),
                  let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return raw }
            return String(decoding: data, as: UTF8.self)
        }
        func headers(_ pairs: [String: String]) -> [String] { pairs.keys.sorted().flatMap { [$0, pairs[$0] ?? ""] } }
        var fields = [[config.spider]]
        for site in config.sites where site.kind == .jar {
            fields.append(["site", site.key, site.api, site.jar, canonical(site.ext)] + headers(site.headers))
        }
        for live in config.lives where live.kind == .jar {
            fields.append(["live", live.name, live.url, live.api, live.jar, canonical(live.ext)] + headers(live.requestHeaders))
        }
        // Only strings and arrays are encoded, including unambiguous field boundaries.
        guard let bytes = try? JSONEncoder().encode(fields) else { return "" }
        return Bytes.hex(Array(SHA256.hash(data: bytes)))
    }

    static func isAllowed(_ repoID: String, config: TVBoxConfig) -> Bool {
        store.allowed(repoID, signature: fingerprint(config))
    }

    static func isRemembered(_ repoID: String, config: TVBoxConfig) -> Bool {
        store.allowed(repoID, signature: fingerprint(config), remembered: true)
    }

    static func requiresConfirmation(_ repoID: String, config: TVBoxConfig) -> Bool {
        store.requiresConfirmation(repoID, signature: fingerprint(config))
    }

    static func reconcile(_ trusted: [String: TVBoxConfig]) {
        store.reconcile(trusted.mapValues(fingerprint))
    }

    static func setAllowed(_ allowed: Bool, for repoID: String, config: TVBoxConfig, remember: Bool = false) {
        store.set(repoID, signature: allowed ? fingerprint(config) : nil, remember: remember)
        JarQuarkSession.invalidate(repoID, accountChanged: false)
    }

    /// A RepoRuntime holds a value snapshot. Compute its potentially large
    /// configuration signature once per snapshot, never cache authorization itself.
    struct Verifier {
        fileprivate let repo: RepoRuntime
        fileprivate let signature: String
        fileprivate let urlKey: String

        init(_ repo: RepoRuntime, source: String) {
            self.repo = repo
            signature = repo.jarSignature
            urlKey = digest(SpiderRef.parse(source).url)
        }

        var allowed: Bool { repo.trusted && store.allowed(repo.id, signature: signature) }
        var remembered: Bool { repo.trusted && store.allowed(repo.id, signature: signature, remembered: true) }

        func check(file: URL? = nil) throws {
            guard repo.trusted else { throw TVBoxError("请先信任当前配置并允许本机运行 JAR") }
            try store.verify(repo.id, signature: signature, key: urlKey, filename: file?.lastPathComponent)
        }

        func enter() throws -> (Bool) -> Void {
            guard repo.trusted else { throw TVBoxError("请先信任当前配置并允许本机运行 JAR") }
            return try store.enter(repo.id, signature: signature)
        }

        func run<T>(_ body: () throws -> T) throws -> T {
            let finish = try enter()
            defer { finish(false) }
            return try body()
        }
    }

    static func verify(_ repo: RepoRuntime, source: String, file: URL? = nil) throws {
        try Verifier(repo, source: source).check(file: file)
    }
}
