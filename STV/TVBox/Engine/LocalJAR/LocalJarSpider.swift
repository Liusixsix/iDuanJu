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
    private var sharedRuntime = false
    private var generation: UUID?
    private struct ActivityStamp: Equatable {
        let generation: UUID
        let account: JarQuarkVault.Version
        let revision: UInt64
    }
    private var detailActivity: ActivityStamp?
    private var preparedActivity: ActivityStamp?
    private var scope: JarQuarkVault.Scope?
    private var bound: JarQuarkVault.Version?
    private var revocation: UUID?
    private var originalSession = ""

    var loginWaitMs: Int {
        lock.lock()
        let active = login
        lock.unlock()
        return active?.remainingMs ?? 0
    }
    private var file: URL?
    private var base: [String: Any] = [:]
    private var detailID = ""
    private var hasHomeCards = false
    // Accessed on this site's serial worker only. Keep in-flight player
    // proxies on the session that produced them across a browsing repair.
    private var mediaSession: String?
    private var cooldown: (until: TimeInterval, version: JarQuarkVault.Version)?
    private let now: () -> TimeInterval

    init(_ host: LocalJarHost, _ repo: RepoRuntime, _ site: TVBoxSite, _ source: String, _ http: TVBoxHttp,
         _ uid: String, _ port: @escaping () -> Int,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) throws {
        self.now = now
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
        let begin = ProcessInfo.processInfo.systemUptime
        let jar: URL
        do {
            let plugin = try host.archive.resolvePlugin(source, http: http, tag: tag, timeoutMs: LocalJarOperation.downloadMs) {
                try check()
                // Explicit one-session grants keep parallel startup. A remembered
                // grant first verifies the exact archive, even when the URL is unchanged.
                if !authorization.remembered { host.startup?.begin(authorization: authorization) }
            }
            jar = plugin.file
            sharedRuntime = plugin.sharedRuntime
            JarTiming.record(.archive, since: begin)
        } catch {
            JarTiming.record(.archive, since: begin, success: false)
            throw error
        }
        file = jar
        try check()
        host.startup?.begin(authorization: authorization)
        let scope = JarQuarkVault.Scope(repoID: repo.id, jar: jar.deletingPathExtension().lastPathComponent)
        self.scope = scope
        revocation = host.vault.revocation(scope)
        let conversion = try bind(scope, version: host.vault.version(scope), jar: jar, ext: ext)
        if let startup = host.startup {
            let waiting = ProcessInfo.processInfo.systemUptime
            try startup.wait(check: check)
            JarTiming.record(.vmWait, since: waiting)
        }
        _ = try call(["_warm": true], seconds: LocalJarOperation.initialize.seconds(site))
        scheduleConversion(conversion, jar: jar)
    }

    private func bind(_ scope: JarQuarkVault.Scope, version: JarQuarkVault.Version,
                      jar: URL, ext: String) throws -> JarConversionCache {
        let runtime = version.profile.isEmpty ? scope.runtime : LocalJarAuthorization.digest(scope.runtime + version.profile)
        let originalSession = LocalJarAuthorization.digest([runtime, uid, site.api, ext].map { "\($0.utf8.count):\($0)" }.joined())
        let runtimeDir = host.directory.appendingPathComponent("runtimes/" + runtime)
        let siteDir = host.directory.appendingPathComponent("sites/" + originalSession)
        let conversion = JarConversionCache(runtime: host.directory.appendingPathComponent("runtimes/" + scope.runtime))
        for dir in [runtimeDir, siteDir, conversion.directory] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        self.originalSession = originalSession
        bound = version
        base = ["runtime": runtime, "runtimeCache": runtimeDir.path, "jar": jar.path,
                "session": sessionID(version), "conversionCache": conversion.directory.path, "cache": siteDir.path,
                "key": site.key, "api": site.api, "ext": ext]
        return conversion
    }

    private func scheduleConversion(_ conversion: JarConversionCache, jar: URL) {
        conversion.schedule(host: host, jar: jar, api: site.api, source: source, config: repo.config, repoID: repo.id, authorization: authorization) { [weak self] in
            guard let self else { throw CancellationError() }
            try self.check()
        }
    }

    private func sessionID(_ version: JarQuarkVault.Version) -> String {
        version.revision == 0 ? originalSession : LocalJarAuthorization.digest(originalSession + ":\(version.revision)")
    }

    /// Only for a manually chosen, already started spider. The archive, identity
    /// and grant are those of the existing session. Never request a page here.
    func prepareIfEvicted() throws {
        try check()
        guard let scope, let generation else { return }
        if bound != host.vault.version(scope) || !host.isWarm(generation) {
            _ = try call(["_warm": true], seconds: LocalJarOperation.initialize.seconds(site))
        }
        // A search may have opened this session before the user picked it.
        // Submit the explicit selection without opening a second spider.
        if let file {
            let runtime = host.directory.appendingPathComponent("runtimes/" + scope.runtime)
            scheduleConversion(JarConversionCache(runtime: runtime), jar: file)
        }
    }

    private func activityStamp() -> ActivityStamp? {
        guard let generation, let scope, let bound, bound == host.vault.version(scope),
              host.isWarm(generation) else { return nil }
        return ActivityStamp(generation: generation, account: bound, revision: JarQuarkSession.revision(for: repo.id))
    }

    private func check() throws {
        lock.lock()
        let cancelled = stopped
        lock.unlock()
        if cancelled { throw CancellationError() }
        try authorization.check(file: file)
    }

    private func call(_ params: [String: Any], seconds: Int? = nil, episode: JarQuark.Episode? = nil,
                      continuation: Bool = false, preparing: ActivityStamp? = nil,
                      session: String? = nil) throws -> String {
        guard let scope else { throw TVBoxError("JAR 尚未初始化") }
        try check()
        let vault = host.vault
        let version = vault.version(scope)
        if session != nil && bound != version { throw CancellationError() }
        if bound?.profile != version.profile {
            // A replacement account needs new plugin files, but the verified
            // archive and converted code are unchanged. Never move a live
            // proxy or settings operation to a different account.
            guard !continuation, preparing == nil, let jar = file, let ext = base["ext"] as? String,
                  vault.revocation(scope) == revocation else { throw CancellationError() }
            mediaSession = nil
            _ = try bind(scope, version: version, jar: jar, ext: ext)
            detailActivity = nil
            preparedActivity = nil
            generation = nil
            hasHomeCards = false
        }
        if let preparing, preparing.account != version || activityStamp() != preparing { throw CancellationError() }
        // JavaHost imports accounts when a source opens. Refresh a previously
        // opened sibling without restarting the VM or reconverting the JAR.
        if !continuation, version != bound {
            mediaSession = nil
            base["session"] = sessionID(version)
            detailActivity = nil
            preparedActivity = nil
            bound = version
        }
        let id = UUID().uuidString
        var input = base
        if let session { input["session"] = session }
        if params["proxy"] != nil, let mediaSession { input["session"] = mediaSession }
        input["params"] = params
        input["request"] = id
        input["deadline"] = seconds ?? LocalJarOperation.request.seconds(site)
        let watch: JarLoginWatch?
        let isDetail = params["ids"] != nil
        let start = ProcessInfo.processInfo.systemUptime
        let stage: JarTiming.Stage?
        if isDetail { stage = .details }
        else if params["play"] != nil { stage = .playback }
        else if (params["spiderUI"] as? [String: Any])?["kind"] as? String == "poll" { stage = .activity }
        else if params["_warm"] != nil { stage = .initialize }
        else if params.isEmpty || params["_homeOnly"] != nil { stage = .home }
        else if params["_recommendationsOnly"] != nil { stage = .recommendations }
        else if params["t"] != nil { stage = .category }
        else { stage = nil }
        var success = false
        var response: String?
        defer { if let stage { JarTiming.record(stage, since: start, success: success) } }
        if (params["play"] != nil || isDetail), let folder = base["cache"] as? String {
            let repoID = repo.id
            watch = JarLoginWatch(folder: URL(fileURLWithPath: folder), detail: isDetail, save: { [weak self] account in
                guard let self else { throw CancellationError() }
                try self.check()
                try vault.save(account, for: scope, expected: version)
                JarQuarkAccounts.changed()
            }, observe: { [weak self] event in
                switch event {
                case .code(let prompt):
                    vault.challenge(scope, expected: version, drive: prompt.drive)
                    JarQuarkAccounts.changed()
                case .confirmed:
                    JarTiming.record(.login, since: start)
                case .ready, .saved, .unsaved:
                    JarTiming.record(.accountReady, since: start)
                    JarQuarkSession.invalidate(repoID)
                case .ended: break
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
            // Reuse the authenticated source only if it also returned content.
            // Otherwise the next request must open a source with the new record.
            if watch?.saved == true, let response, let result = LenientJson.objectOrNull(response) {
                let usable = isDetail ? result.optJSONArray("list")?.isEmpty == false : !PlayerResult.fromJSON(result).urls.isEmpty
                let expected = JarQuarkVault.Version(profile: version.profile, revision: version.revision + 1)
                if usable, vault.version(scope) == expected { bound = expected }
            }
        }
        watch?.start()
        do {
            func invoke(_ path: String?) throws -> String {
                input["cloudAccounts"] = path
                return try host.request(input, authorization: authorization) {
                    try self.check()
                    guard vault.version(scope).profile == version.profile else { throw CancellationError() }
                    if let preparing, self.activityStamp() != preparing { throw CancellationError() }
                }
            }
            // Existing proxy handles and open settings windows belong to their
            // original native session. Never re-import an account per video segment.
            let value = try continuation ? invoke(nil) : vault.withAccount(scope, version: version, invoke)
            if let reason = watch?.reason { throw TVBoxError(reason) }
            let key = sharedRuntime ? "runtime" : "session"
            if let identity = input[key] as? String { generation = host.recordUse(key + ":" + identity) }
            success = true
            response = value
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
        return try call(["spiderUI": event], seconds: 6, continuation: true)
    }

    /// An inner plugin error or a missing list must not become a cached empty page.
    /// A home may legitimately contain only categories. An empty list is also valid.
    private func page(_ params: [String: Any], _ title: String, operation: LocalJarOperation = .browse,
                      acceptsClasses: Bool = false) throws -> String {
        let request = { (limit: Int, session: String?) in
            let text = try self.call(params, seconds: limit, session: session)
            return try self.validatePage(text, params, title, acceptsClasses: acceptsClasses)
        }
        guard acceptsClasses || params["t"] != nil else { return try request(operation.seconds(site), nil) }
        return try readSite(home: acceptsClasses, seconds: operation.seconds(site), request)
    }

    private func validatePage(_ text: String, _ params: [String: Any], _ title: String, acceptsClasses: Bool) throws -> String {
        let root = try VodMapper.root(text, title)
        let entries = root.optJSONArray("list")
        if params["_homeOnly"] != nil { hasHomeCards = entries?.isEmpty == false }
        let classes = acceptsClasses ? root.optJSONArray("class") : nil
        let hasData = entries?.isEmpty == false || classes?.isEmpty == false
        let failureField = ["error", "errorCode"].contains { key in
            !["", "0", "false", "null"].contains(root.string(key).trimmed.lowercased())
        }
        let code = J.int(root["code"])
        let failed = failureField || code >= 400 || code < 0
        // Recommendation-only sites can legitimately return {} in phase one.
        let pending = params["_homeOnly"] != nil && !root.has("list") && !root.has("class")
        if !hasData, failed || (entries == nil && classes == nil && !pending) {
            let note = acceptsClasses ? "没有返回分类或推荐列表" : "没有返回视频列表"
            throw LocalJarHost.sourceFailure(root, site: site.name, stage: title, fallback: note)
        }
        return text
    }

    // A failed endpoint lookup can leave a live spider with no base URL.
    // Reopen only this source within the same runtime and disk caches. A new
    // Swift wrapper alone would pick up the same broken Java session.
    private func readSite(home: Bool, seconds: Int, _ request: (Int, String?) throws -> String) throws -> String {
        try check()
        guard let scope else { throw TVBoxError("JAR 尚未初始化") }
        let version = host.vault.version(scope)
        if let cooldown, cooldown.version == version, now() < cooldown.until {
            throw TVBoxError("站点地址暂不可用，请稍后重试")
        }
        cooldown = nil
        let deadline = now() + Double(seconds)
        let revision = JarQuarkSession.revision(for: repo.id)
        do { return try request(seconds, nil) }
        catch let issue as TVBoxError where issue == LocalJarHost.missingEndpoint {
            // No automatic replay of a login, player, proxy or settings action.
            // Share the original request budget, including re-opening the home.
            func verifySession() throws {
                try check()
                guard bound == version, host.vault.version(scope) == version,
                      host.vault.revocation(scope) == revocation,
                      JarQuarkSession.revision(for: repo.id) == revision else { throw CancellationError() }
            }
            func remaining() throws -> Int {
                try verifySession()
                let left = Int(deadline - now())
                guard left > 0 else { throw issue }
                return min(left, LocalJarOperation.request.seconds(site))
            }
            let began = ProcessInfo.processInfo.systemUptime
            var restored = false
            defer { JarTiming.record(.recovery, since: began, success: restored) }
            let fresh = LocalJarAuthorization.digest(originalSession + ":" + UUID().uuidString)
            do {
                if !home {
                    let params: [String: Any] = host.splitHome ? ["_homeOnly": true] : [:]
                    let text = try call(params, seconds: remaining(), session: fresh)
                    _ = try validatePage(text, params, "首页", acceptsClasses: true)
                }
                let result = try request(remaining(), fresh)
                try verifySession()
                base["session"] = fresh
                detailActivity = nil
                preparedActivity = nil
                restored = true
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try check()
                cooldown = (now() + 12, version)
                throw error
            }
        }
    }

    func homeContent(filter: Bool) throws -> String {
        try page(host.splitHome ? ["_homeOnly": true] : [:], "首页", acceptsClasses: true)
    }

    func homeVideoContent() throws -> String {
        guard host.splitHome else { return "" }
        // Some spiders return their very first cards only in this phase. They
        // still need the cold browse deadline while converting new classes.
        return try page(["_recommendationsOnly": true], "推荐", operation: hasHomeCards ? .request : .browse)
    }

    func categoryContent(tid: String, pg: String, filter: Bool, extend: [String: String]) throws -> String {
        let json = try JSONSerialization.data(withJSONObject: extend)
        return try page(["t": tid, "pg": pg, "filters": String(decoding: json, as: UTF8.self)], "分类")
    }

    func searchContent(key: String, quick: Bool, pg: String) throws -> String {
        try page(["wd": key, "pg": pg], "搜索", operation: .request)
    }

    func detailContent(ids: [String]) throws -> String {
        detailActivity = nil
        let revision = JarQuarkSession.revision(for: repo.id)
        let params = ["ids": ids.joined(separator: ","), "_detailRevision": String(revision)]
        let text = try readSite(home: false, seconds: LocalJarOperation.request.seconds(site)) { seconds, session in
            let result = try call(params, seconds: seconds, session: session)
            if session != nil {
                let page = try VodMapper.root(result, "详情")
                guard page.optJSONArray("list")?.first is JSONObject else {
                    throw LocalJarHost.sourceFailure(page, site: site.name, stage: "详情", fallback: "没有返回有效内容")
                }
            }
            return result
        }
        detailID = ids.first ?? ""
        if host.prepareActivity, ids.count == 1, !detailID.isEmpty, !text.isEmpty,
           let stamp = activityStamp(), stamp.revision == revision { detailActivity = stamp }
        return text
    }

    /// The engine calls this only for a mapped, playable detail. It may have
    /// been a cache hit, so recheck the last native detail before touching Java.
    func preparePlaybackIfNeeded(detail: String) throws {
        try check()
        guard host.prepareActivity, detail == detailID, let stamp = detailActivity,
              preparedActivity != stamp, activityStamp() == stamp else { return }
        detailActivity = nil
        try pollActivity(preparing: stamp)
    }

    private func pollActivity(preparing: ActivityStamp? = nil) throws {
        // Read only. Never open a link, click, invoke an action or request media.
        preparedActivity = nil
        let revision = JarQuarkSession.revision(for: repo.id)
        let answer = try call(["spiderUI": ["kind": "poll"]], seconds: 6, preparing: preparing)
        guard let root = LenientJson.objectOrNull(answer), root["ui"] is JSONObject,
              let stamp = activityStamp(), stamp.revision == revision else { return }
        preparedActivity = stamp
    }

    func playerContent(flag: String, id: String, vipFlags: [String]) throws -> String {
        try play(flag: flag, id: id, detail: detailID)
    }

    func play(flag: String, id: String, detail: String, episodeIndex: Int? = nil) throws -> String {
        detailActivity = nil
        let direct = VodMapper.confirmedDirect(flag: flag, id: id)
        if host.prepareActivity, preparedActivity == nil || preparedActivity != activityStamp(), !direct {
            try? pollActivity()
            try check()
        }
        let episode = episodeIndex.map { JarQuark.Episode(site: uid, detail: detail, index: $0) }
        var params: [String: Any] = ["flag": flag, "play": id, "detailID": detail]
        if direct {
            params["_direct"] = true
            params["_detailRevision"] = String(JarQuarkSession.revision(for: repo.id))
        }
        let raw = try call(params, episode: episode)
        let started = ProcessInfo.processInfo.systemUptime
        var recovered = false
        defer { JarTiming.record(.address, since: started, success: recovered) }
        let answer = try JarPlayback.normalize(raw, flag: flag) { handle in
            try check()
            let answer = try host.request(["command": "directMedia", "url": handle], authorization: authorization, check: check)
            return try JarPlayback.direct(answer, allowed: JarProxy.publicMedia)
        }
        mediaSession = base["session"] as? String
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
        let answer = try call(JarProxy.request(params), seconds: 30, continuation: true)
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
