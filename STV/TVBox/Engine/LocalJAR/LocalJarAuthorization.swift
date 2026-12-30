import Foundation
import CryptoKit

/// Grants are process-local. Neither a saved v1 grant, a restored history item nor
/// relaunch after a native crash may start Java until the user explicitly opts in.
enum LocalJarAuthorization {
    private static let lock = NSLock()

    static func digest(_ value: String) -> String {
        Bytes.hex(Array(SHA256.hash(data: Data(value.utf8))))
    }

    private static var grants: [String: [String: String]] = [:] // protected by lock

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
        lock.lock()
        let stored = grants[repoID]?["config"]
        lock.unlock()
        guard let stored, !stored.isEmpty else { return false }
        return stored == fingerprint(config)
    }

    static func setAllowed(_ allowed: Bool, for repoID: String, config: TVBoxConfig) {
        let grant = allowed ? ["config": fingerprint(config)] : nil
        lock.lock()
        grants[repoID] = grant
        lock.unlock()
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

        func check(file: URL? = nil) throws {
            try LocalJarAuthorization.verify(self, file: file)
        }
    }

    static func verify(_ repo: RepoRuntime, source: String, file: URL? = nil) throws {
        try Verifier(repo, source: source).check(file: file)
    }

    /// Pin the first verified bytes at each URL for the duration of this grant.
    /// Includes mutable URLs and imports with no checksum in the configuration.
    private static func verify(_ verifier: Verifier, file: URL?) throws {
        let repo = verifier.repo, signature = verifier.signature, urlKey = verifier.urlKey
        lock.lock()
        defer { lock.unlock() }
        guard repo.trusted, !signature.isEmpty, var grant = grants[repo.id],
              grant["config"] == signature else { throw TVBoxError("请先信任当前配置并允许本机运行 JAR") }
        guard let file else { return }
        // JarArchive returns a content-addressed filename after verifying its bytes.
        if let pinned = grant[urlKey] {
            guard pinned == file.lastPathComponent else { throw TVBoxError("JAR 文件已变更，请核实来源后关闭并重新启用本机 JAR") }
        } else {
            grant[urlKey] = file.lastPathComponent
            grants[repo.id] = grant
        }
    }
}
