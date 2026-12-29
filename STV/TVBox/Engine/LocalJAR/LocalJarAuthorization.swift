import Foundation
import CryptoKit

/// Deliberately outside the synced stv.* preferences. A previously trusted script
/// source (or a restored backup of the TVBox config) cannot silently opt into JNI.
enum LocalJarAuthorization {
    private static let lock = NSLock()

    static func digest(_ value: String) -> String {
        Bytes.hex(Array(SHA256.hash(data: Data(value.utf8))))
    }

    private static func key(_ id: String) -> String { "local.jar.v1." + digest(id) }

    private static func fingerprint(_ config: TVBoxConfig) -> String {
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
        let stored = UserDefaults.standard.dictionary(forKey: key(repoID))?["config"] as? String
        guard let stored, !stored.isEmpty else { return false }
        return stored == fingerprint(config)
    }

    static func setAllowed(_ allowed: Bool, for repoID: String, config: TVBoxConfig) {
        lock.lock()
        defer { lock.unlock() }
        if allowed {
            UserDefaults.standard.set(["config": fingerprint(config)], forKey: key(repoID))
        } else {
            UserDefaults.standard.removeObject(forKey: key(repoID))
        }
    }

    /// Pin the first verified bytes at each URL for the duration of this grant.
    /// Includes mutable URLs and imports with no checksum in the configuration.
    static func verify(_ repo: RepoRuntime, source: String, file: URL? = nil) throws {
        let signature = fingerprint(repo.config)
        let pref = key(repo.id)
        lock.lock()
        defer { lock.unlock() }
        guard repo.trusted, !signature.isEmpty, var grant = UserDefaults.standard.dictionary(forKey: pref) as? [String: String],
              grant["config"] == signature else { throw TVBoxError("请先信任当前配置并允许本机运行 JAR") }
        guard let file else { return }
        let urlKey = digest(SpiderRef.parse(source).url)
        // JarArchive returns a content-addressed filename after verifying its bytes.
        if let pinned = grant[urlKey] {
            guard pinned == file.lastPathComponent else { throw TVBoxError("JAR 文件已变更，请核实来源后关闭并重新启用本机 JAR") }
        } else {
            grant[urlKey] = file.lastPathComponent
            UserDefaults.standard.set(grant, forKey: pref)
        }
    }
}
