import Foundation

/// One source on a serial SpiderSession thread. Only interrupt() runs concurrently.
final class LocalJarSpider: Spider {
    private let host: LocalJarHost
    private let repo: RepoRuntime
    private let site: TVBoxSite
    private let source: String
    private let http: TVBoxHttp
    private let uid: String
    private let port: () -> Int
    private let tag = NSObject()
    private let lock = NSLock()
    private var stopped = false
    private var current: String?
    private var file: URL?
    private var base: [String: Any] = [:]
    private var detailID = ""

    init(_ host: LocalJarHost, _ repo: RepoRuntime, _ site: TVBoxSite, _ source: String, _ http: TVBoxHttp,
         _ uid: String, _ port: @escaping () -> Int) {
        self.host = host
        self.repo = repo
        self.site = site
        self.source = source
        self.http = http
        self.uid = uid
        self.port = port
    }

    func start(ext: String) throws {
        try check()
        let jar = try host.archive.resolve(source, http: http, tag: tag, timeoutMs: 30_000)
        file = jar
        try check()
        let runtime = LocalJarAuthorization.digest(repo.id + ":" + jar.lastPathComponent)
        let session = LocalJarAuthorization.digest([runtime, uid, site.api, ext].map { "\($0.utf8.count):\($0)" }.joined())
        let runtimeDir = host.directory.appendingPathComponent("runtimes/" + runtime)
        let siteDir = host.directory.appendingPathComponent("sites/" + session)
        for dir in [runtimeDir, siteDir] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        base = ["runtime": runtime, "runtimeCache": runtimeDir.path, "jar": jar.path, "session": session,
                "cache": siteDir.path, "key": site.key, "api": site.api, "ext": ext]
        _ = try call(["_warm": true], seconds: 45)
    }

    private func check() throws {
        lock.lock()
        let cancelled = stopped
        lock.unlock()
        if cancelled { throw CancellationError() }
        try LocalJarAuthorization.verify(repo, source: source, file: file)
    }

    private func call(_ params: [String: Any], seconds: Int? = nil) throws -> String {
        guard file != nil else { throw TVBoxError("JAR 尚未初始化") }
        let id = UUID().uuidString
        var input = base
        input["params"] = params
        input["request"] = id
        input["deadline"] = seconds ?? min(60, max(1, site.timeoutMs / 1000))
        lock.lock()
        current = id
        lock.unlock()
        defer { lock.lock(); current = nil; lock.unlock() }
        return try host.request(input, check: check)
    }

    func homeContent(filter: Bool) throws -> String {
        // JavaHost already merges homeVideoContent into the home response.
        try call([:])
    }

    func categoryContent(tid: String, pg: String, filter: Bool, extend: [String: String]) throws -> String {
        let json = try JSONSerialization.data(withJSONObject: extend)
        return try call(["t": tid, "pg": pg, "filters": String(decoding: json, as: UTF8.self)])
    }

    func searchContent(key: String, quick: Bool, pg: String) throws -> String {
        try call(["wd": key, "pg": pg])
    }

    func detailContent(ids: [String]) throws -> String {
        let text = try call(["ids": ids.joined(separator: ",")])
        detailID = ids.first ?? ""
        return text
    }

    func playerContent(flag: String, id: String, vipFlags: [String]) throws -> String {
        try play(flag: flag, id: id, detail: detailID)
    }

    func play(flag: String, id: String, detail: String) throws -> String {
        try call(["flag": flag, "play": id, "detailID": detail])
    }

    func action(_ action: String) throws -> String { try call(["spiderAction": action]) }

    func liveContent(url: String) throws -> String {
        throw TVBoxError("本机 JAR 引擎暂不支持 liveContent 直播列表")
    }

    func proxyLocal(_ params: [String: String]) throws -> ProxyReply? {
        let answer = try call(JarProxy.request(params), seconds: 30)
        return try JarProxy.reply(answer, port: port(), siteKey: uid)
    }

    func interrupt() {
        lock.lock()
        let id = stopped ? nil : current
        stopped = true
        lock.unlock()
        host.archive.cancel(tag: tag)
        if let id { host.cancel(id) }
    }

    func resume() {
        lock.lock()
        stopped = false
        lock.unlock()
    }
}
