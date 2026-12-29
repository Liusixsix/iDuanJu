import Foundation

/// Keep the host deadline and the outer watchdog in sync. A cold start may
/// download the archive and translate DEX before a source can serve any data.
enum LocalJarOperation {
    case initialize, browse, request

    static let downloadMs = 30_000

    func seconds(_ site: TVBoxSite) -> Int {
        let configured = (min(150_000, max(0, site.timeoutMs)) + 999) / 1000
        // Keep a cold DEX load viable. Once initialized, bound failed lookups
        // instead of holding the player for a full minute per candidate.
        if self == .request { return min(20, max(10, configured)) }
        return max(90, configured)
    }

    func watchdogMs(_ site: TVBoxSite) -> Int {
        seconds(site) * 1000 + (self == .request ? 2_000 : 5_000) + (self == .initialize ? Self.downloadMs : 0)
    }
}

/// One source on a serial SpiderSession thread. Only interrupt() runs concurrently.
final class LocalJarSpider: Spider {
    private let authorization: LocalJarAuthorization.Verifier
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
    private var login: JarLoginWatch?
    private var preparedActivity = false

    var loginWaitMs: Int {
        lock.lock()
        let active = login
        lock.unlock()
        return active?.remainingMs ?? 0
    }
    private var file: URL?
    private var base: [String: Any] = [:]
    private var detailID = ""

    init(_ host: LocalJarHost, _ repo: RepoRuntime, _ site: TVBoxSite, _ source: String, _ http: TVBoxHttp,
         _ uid: String, _ port: @escaping () -> Int) throws {
        let verifier = LocalJarAuthorization.Verifier(repo, source: source)
        try verifier.check()
        authorization = verifier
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
        let jar = try host.archive.resolve(source, http: http, tag: tag, timeoutMs: LocalJarOperation.downloadMs)
        file = jar
        try check()
        let runtime = LocalJarAuthorization.digest(repo.id + ":" + jar.lastPathComponent)
        let session = LocalJarAuthorization.digest([runtime, uid, site.api, ext].map { "\($0.utf8.count):\($0)" }.joined())
        let runtimeDir = host.directory.appendingPathComponent("runtimes/" + runtime)
        let siteDir = host.directory.appendingPathComponent("sites/" + session)
        let conversion = JarConversionCache(runtime: runtimeDir)
        for dir in [runtimeDir, siteDir, conversion.directory] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        base = ["runtime": runtime, "runtimeCache": runtimeDir.path, "jar": jar.path, "session": session,
                "conversionCache": conversion.directory.path, "cache": siteDir.path, "key": site.key, "api": site.api, "ext": ext]
        _ = try call(["_warm": true], seconds: LocalJarOperation.initialize.seconds(site))
        conversion.schedule(host: host, jar: jar, api: site.api, source: source, config: repo.config) { [weak self] in
            guard let self else { throw CancellationError() }
            try self.check()
        }
    }

    private func check() throws {
        lock.lock()
        let cancelled = stopped
        lock.unlock()
        if cancelled { throw CancellationError() }
        try authorization.check(file: file)
    }

    private func call(_ params: [String: Any], seconds: Int? = nil, episode: JarQuark.Episode? = nil) throws -> String {
        guard file != nil else { throw TVBoxError("JAR 尚未初始化") }
        let id = UUID().uuidString
        var input = base
        input["params"] = params
        input["request"] = id
        input["deadline"] = seconds ?? LocalJarOperation.request.seconds(site)
        let watch: JarLoginWatch?
        let isDetail = params["ids"] != nil
        let start = ProcessInfo.processInfo.systemUptime
        let stage: JarTiming.Stage? = isDetail ? .details : params["play"] != nil ? .playback : params["_warm"] != nil ? .initialize : nil
        var success = false
        defer { if let stage { JarTiming.record(stage, since: start, success: success) } }
        if (params["play"] != nil || isDetail), let folder = base["cache"] as? String {
            let repoID = repo.id
            watch = JarLoginWatch(folder: URL(fileURLWithPath: folder), detail: isDetail, observe: { [weak self] event in
                if event == .quarkConfirmed { JarTiming.record(.login, since: start) }
                if event == .quarkReady {
                    JarTiming.record(.accountReady, since: start)
                    JarQuarkSession.invalidate(repoID)
                }
                DispatchQueue.main.async { [weak self] in
                    if case .code = event, self?.isCurrent(id) != true { return }
                    JarLoginPresenter.shared.update(event, request: id, site: self?.site.name ?? "", episode: episode) { [weak self] in
                        self?.cancelLogin(id)
                    }
                }
            }, cancel: { [weak self] _ in
                if let self, self.isCurrent(id) { self.host.cancel(id) }
            })
        } else { watch = nil }
        lock.lock()
        current = id
        login = watch
        lock.unlock()
        defer {
            lock.lock(); current = nil; login = nil; lock.unlock()
            watch?.requestFinished()
        }
        watch?.start()
        do {
            let value = try host.request(input, check: check)
            if let reason = watch?.reason { throw TVBoxError(reason) }
            success = true
            return value
        } catch {
            if let reason = watch?.reason { throw TVBoxError(reason) }
            throw error
        }
    }

    private func isCurrent(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return current == id && !stopped
    }

    private func cancelLogin(_ id: String) {
        lock.lock()
        let active = current == id ? login : nil
        lock.unlock()
        active?.abandon()
    }

    func window(_ event: [String: Any]) throws -> String {
        let kind = event["kind"] as? String
        defer { if kind == "item" || kind == "click" { JarQuarkSession.invalidate(repo.id) } }
        return try call(["spiderUI": event], seconds: 6)
    }

    /// An inner plugin error or a missing list must not become a cached empty page.
    /// A home may legitimately contain only categories. An empty list is also valid.
    private func page(_ params: [String: Any], _ title: String, operation: LocalJarOperation = .browse,
                      acceptsClasses: Bool = false) throws -> String {
        let text = try call(params, seconds: operation.seconds(site))
        let root = try VodMapper.root(text, title)
        let entries = root.optJSONArray("list")
        let classes = acceptsClasses ? root.optJSONArray("class") : nil
        let hasData = entries?.isEmpty == false || classes?.isEmpty == false
        let error = root.string("error").trimmed
        let code = J.int(root["code"])
        let failed = (!error.isEmpty && !["0", "false", "null"].contains(error)) || code >= 400 || code < 0
        if !hasData, failed || (entries == nil && classes == nil) {
            let reason = J.firstNonEmpty(failed ? error : "", root.string("msg"), root.string("message"))
            let note = reason.isEmpty ? (acceptsClasses ? "没有返回分类或推荐列表" : "没有返回视频列表") : String(reason.prefix(160))
            throw TVBoxError("「\(site.name)」\(title)\(note)")
        }
        return text
    }

    func homeContent(filter: Bool) throws -> String {
        // JavaHost already merges homeVideoContent into the home response.
        try page([:], "首页", acceptsClasses: true)
    }

    func categoryContent(tid: String, pg: String, filter: Bool, extend: [String: String]) throws -> String {
        let json = try JSONSerialization.data(withJSONObject: extend)
        return try page(["t": tid, "pg": pg, "filters": String(decoding: json, as: UTF8.self)], "分类")
    }

    func searchContent(key: String, quick: Bool, pg: String) throws -> String {
        try page(["wd": key, "pg": pg], "搜索", operation: .request)
    }

    func detailContent(ids: [String]) throws -> String {
        let text = try call(["ids": ids.joined(separator: ",")])
        detailID = ids.first ?? ""
        return text
    }

    func playerContent(flag: String, id: String, vipFlags: [String]) throws -> String {
        try play(flag: flag, id: id, detail: detailID)
    }

    func play(flag: String, id: String, detail: String, episodeIndex: Int? = nil) throws -> String {
        // A read-only state poll asks JavaHost to create its emulated Activity.
        // No arbitrary action, link or click is dispatched on the user's behalf.
        if !preparedActivity, host === LocalJarHost.shared {
            preparedActivity = true
            _ = try? window(["kind": "poll"])
            try check()
        }
        let episode = episodeIndex.map { JarQuark.Episode(site: uid, detail: detail, index: $0) }
        let raw = try call(["flag": flag, "play": id, "detailID": detail], episode: episode)
        let started = ProcessInfo.processInfo.systemUptime
        var recovered = false
        defer { JarTiming.record(.address, since: started, success: recovered) }
        let answer = try JarPlayback.normalize(raw, flag: flag) { handle in
            try check()
            let answer = try host.request(["command": "directMedia", "url": handle], check: check)
            return try JarPlayback.direct(answer, allowed: JarProxy.publicMedia)
        }
        recovered = true
        return answer
    }

    func action(_ action: String) throws -> String {
        defer { JarQuarkSession.invalidate(repo.id) }
        return try call(["spiderAction": action])
    }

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
        let watch = login
        lock.unlock()
        watch?.close()
        host.archive.cancel(tag: tag)
        if let id { host.cancel(id) }
    }

    func resume() {
        lock.lock()
        stopped = false
        lock.unlock()
    }
}
