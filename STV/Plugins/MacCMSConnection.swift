import Foundation
import CryptoKit

/// Device-local only. A subscription or cloud restore must never grant itself LAN access.
struct CMSConnection: Codable, Equatable {
    var allowHTTP = false
    var allowLAN = false
    var seconds = 15
    var agent = ""
    var referer = ""

    // Keep this key outside the app backup and WebDAV namespaces.
    static func key(_ api: String) -> String {
        "local.cms.connection." + Data(SHA256.hash(data: Data(api.utf8))).base64EncodedString()
    }

    static func read(_ api: String) -> Self {
        guard let data = UserDefaults.standard.data(forKey: key(api)),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save(_ api: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key(api))
    }

    static func remove(_ api: String) {
        UserDefaults.standard.removeObject(forKey: key(api))
        CMSRequest.actions.removeObject(forKey: api as NSString)
    }

    var timeout: Int { min(60, max(5, seconds)) * 1000 }

    var headers: [String: String] {
        var h = ["User-Agent": agent.trimmed.nonEmptyOr(PluginHostContext.defaultUA)]
        if !referer.trimmed.isEmpty { h["Referer"] = referer.trimmed }
        return h
    }

    func validate() throws {
        guard [agent, referer].allSatisfy({ $0.count <= 512 && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw ProviderError.invalid("请求头不能包含换行或超过 512 个字符")
        }
        if !referer.trimmed.isEmpty {
            guard let t = TVBoxUrl.target(referer), t.user == nil, t.password == nil, t.url.query == nil else {
                throw ProviderError.invalid("Referer 请使用不含账号、密码和查询参数的 HTTP(S) 地址")
            }
        }
    }
}

/// All actions share the same decoding, redirect policy and size budget as the TVBox transport.
enum CMSRequest {
    private static let net = TVBoxNet()
    static let actions = NSCache<NSString, NSString>()

    static func fetch(_ api: String, _ query: [String: String], options: CMSConnection? = nil) async throws -> [String: Any] {
        let settings = options ?? CMSConnection.read(api)
        try settings.validate()
        let base = try CMSStore.normalize(api, allowHTTP: settings.allowHTTP, allowLAN: settings.allowLAN)
        guard base == api || !api.lowercased().hasPrefix("http://") || settings.allowHTTP else {
            throw ProviderError.invalid("请在此采集站的网络设置中确认是否允许 HTTP")
        }
        var q = query
        if query["ac"] == "detail", let action = actions.object(forKey: api as NSString) {
            q["ac"] = action as String
        }

        func request(_ params: [String: String]) async throws -> (body: [String: Any], xml: Bool) {
            try Task.checkCancellation()
            guard let u = MacCMSProvider.url(base, params) else { throw ProviderError.invalid("采集接口地址无效") }
            let limit = 8 << 20
            var fixture = URLRequest(url: u)
            fixture.allHTTPHeaderFields = settings.headers
            let response: NetResponse
            if let reply = PluginFixtures.responder?(fixture) {
                response = NetResponse(code: reply.status, url: u.absoluteString, headers: reply.headers.mapValues { [$0] }, body: reply.body)
            } else {
                let scope = TVBoxNet.Scope(net, NetRules(allowPrivate: settings.allowLAN, httpsOnly: !settings.allowHTTP))
                let req = NetRequest(url: u.absoluteString, headers: settings.headers, timeoutMs: settings.timeout, maxBytes: limit, loopback: false)
                response = try await scope.fetch(req)
            }
            guard response.ok else { throw ProviderError.upstream("采集站 HTTP \(response.code) · \(u.host ?? "")") }
            guard response.body.count <= limit else { throw ProviderError.upstream("采集站响应超过 8 MB") }
            let text = response.text().withoutBOM.trimmed
            let parsed = try CmsSpider.decode(text)
            guard parsed.optJSONArray("list") != nil || parsed.optJSONArray("class") != nil else {
                throw ProviderError.upstream("采集接口缺少 list/class")
            }
            return (parsed.dictionary, text.hasPrefix("<"))
        }

        let result = try await request(q)
        if q["ac"] == "list" {
            actions.setObject(result.xml ? "videolist" : "detail", forKey: api as NSString)
        } else if q["ac"] == "detail", result.xml {
            // A restored site may not have fetched its category list on this device yet.
            actions.setObject("videolist", forKey: api as NSString)
            q["ac"] = "videolist"
            if let items = result.body["list"] as? [[String: Any]],
               items.contains(where: { !PluginOut.s($0["vod_play_url"]).isEmpty }) { return result.body }
            return try await request(q).body
        }
        return result.body
    }

    static func checkPlayback(_ site: CMSSite) async throws -> String {
        let provider = MacCMSProvider(source: site.source, site: site)
        let page = try await provider.list(SiteCategory(id: "", title: "最新", path: ""), page: 1)
        guard let item = page.items.first else { throw ProviderError.upstream("首页没有可检测的影片") }
        let detail = try await provider.detail(item)
        guard let ep = detail.episodes.first else { throw ProviderError.upstream("详情没有可检测的剧集") }
        let video = try await provider.resolve(item, ep)
        guard let first = video.streams.first else { throw ProviderError.upstream("没有可检测的线路") }
        return try await SourceProbe.check(first, net: net)
    }
}

/// User-initiated only. HEAD does not download the film, and is not proof of successful decoding.
enum SourceProbe {
    static func check(_ stream: HGStream, net: TVBoxNet) async throws -> String {
        guard let target = TVBoxUrl.target(stream.url), !TVBoxNet.isLoopback(stream.url) else {
            return "已解析，暂不探测本机代理或非 HTTP 线路"
        }
        let scope = TVBoxNet.Scope(net, NetRules(allowPrivate: stream.lan == true))
        let r = try await scope.fetch(NetRequest(url: target.url.absoluteString, method: "HEAD", headers: stream.headers,
                                               timeoutMs: 8000, redirect: false, maxBytes: 0, loopback: false))
        if r.code == 405 || r.code == 501 { return "已解析，服务器不支持 HEAD 检测" }
        if (300...399).contains(r.code) { return "已解析，媒体地址需要跳转，未验证最终响应" }
        guard r.ok else { throw ProviderError.upstream("媒体地址返回 HTTP \(r.code)") }
        let mime = r.header("Content-Type")?.substringBefore(";").lowercased() ?? ""
        if mime.contains("html") || mime.contains("json") { return "媒体地址返回了 \(mime)，请检查线路" }
        return "媒体地址可达 · HTTP \(r.code)" + (mime.isEmpty ? "" : " · \(mime)")
    }
}
