import Foundation
import Combine
import CryptoKit

/// 苹果 CMS (maccms v10) 采集接口: built-in generic adapter, no JS needed.
struct CMSSite: Codable, Hashable, Identifiable {
    var key: String
    var name: String
    var api: String
    var adult: Bool = false
    var enabled: Bool = true
    var categories: [PluginCategory] = []
    var origin: String = "manual"
    var id: String { key }
    var source: DramaSource { .cms(key) }

    static func key(for api: String) -> String {
        String(Insecure.MD5.hash(data: Data(api.utf8)).map { String(format: "%02x", $0) }.joined().prefix(10))
    }
}

@MainActor
final class CMSStore: ObservableObject {
    static let shared = CMSStore()
    @Published private(set) var sites: [CMSSite] = []
    @Published private(set) var revision = 0
    private let d = UserDefaults.standard
    private static let key = "stv.cms.sites"

    nonisolated(unsafe) private static var snap: [String: CMSSite] = [:]
    nonisolated(unsafe) private static var order: [String] = []
    nonisolated private static let lock = NSLock()
    nonisolated static func site(_ key: String) -> CMSSite? { lock.lock(); defer { lock.unlock() }; return snap[key] }
    nonisolated static func sources() -> [DramaSource] {
        lock.lock(); defer { lock.unlock() }
        return order.compactMap { snap[$0] }.filter(\.enabled).map(\.source)
    }

    private init() {
        sites = d.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([CMSSite].self, from: $0) } ?? []
        publish()
    }

    private func publish() {
        Self.lock.lock()
        Self.snap = Dictionary(uniqueKeysWithValues: sites.map { ($0.key, $0) })
        Self.order = sites.map(\.key)
        Self.lock.unlock()
        revision += 1
    }
    private func save() {
        if let data = try? JSONEncoder().encode(sites) { d.set(data, forKey: Self.key) }
        publish()
    }
    func reloadFromDefaults() {
        sites = d.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([CMSSite].self, from: $0) } ?? []
        publish()
    }

    nonisolated static func normalize(_ api: String, allowHTTP: Bool = false, allowLAN: Bool = false) throws -> String {
        var s = api.trimmed
        if !allowHTTP, s.hasPrefixIgnoringCase("http://") { s = "https://" + s.dropFirst(7) }
        guard let t = TVBoxUrl.target(s), t.user == nil, t.password == nil, !TVBoxNet.isLoopback(s),
              var c = URLComponents(string: s), let host = c.host, !host.isEmpty else {
            throw ProviderError.invalid("请填写有效的 HTTP(S) 采集接口，不能使用本机地址")
        }
        guard allowLAN || !TVBoxNet.isPrivateAddress(s) else {
            throw ProviderError.invalid("请在这条采集站的网络设置中允许局域网访问")
        }
        c.queryItems = c.queryItems?.filter { !["ac", "t", "pg", "wd", "ids", "h"].contains($0.name.lowercased()) }
        if c.queryItems?.isEmpty == true { c.queryItems = nil }
        c.fragment = nil
        guard let url = c.url else { throw ProviderError.invalid("采集接口地址无效") }
        return url.absoluteString
    }

    /// Validates by fetching the class list, then saves.
    @discardableResult
    func add(name: String, api raw: String, adult: Bool, origin: String = "manual", options: CMSConnection? = nil) async throws -> CMSSite {
        let api = try Self.normalize(raw, allowHTTP: options?.allowHTTP ?? false, allowLAN: options?.allowLAN ?? false)
        let cats = try await MacCMSProvider.fetchCategories(api: api, options: options)
        try Task.checkCancellation()
        options?.save(api)
        var site = CMSSite(key: CMSSite.key(for: api), name: name.isEmpty ? (URL(string: api)?.host ?? "采集站") : name, api: api,
                           adult: adult, categories: cats, origin: origin)
        if let i = sites.firstIndex(where: { $0.key == site.key }) { site.enabled = sites[i].enabled; sites[i] = site } else { sites.append(site) }
        save()
        return site
    }
    #if DEBUG
    func debugInsert(_ site: CMSSite) { sites.removeAll { $0.key == site.key }; sites.append(site); save() }
    #endif
    func remove(_ key: String) {
        if let site = sites.first(where: { $0.key == key }) { CMSConnection.remove(site.api) }
        sites.removeAll { $0.key == key }
        save()
    }
    func setEnabled(_ key: String, _ on: Bool) { if let i = sites.firstIndex(where: { $0.key == key }) { sites[i].enabled = on; save() } }
    func setAdult(_ key: String, _ on: Bool) { if let i = sites.firstIndex(where: { $0.key == key }) { sites[i].adult = on; save() } }
    func cacheCategories(_ key: String, _ cats: [PluginCategory]) {
        guard let i = sites.firstIndex(where: { $0.key == key }), sites[i].categories != cats else { return }
        sites[i].categories = cats; save()
    }
    var visibleSites: [CMSSite] { sites.filter { !$0.adult || SourceGate.shared.unlocked } }
}

struct MacCMSProvider: SiteProvider {
    let source: DramaSource
    let site: CMSSite

    init(source: DramaSource, site: CMSSite) { self.source = source; self.site = site }

    static func url(_ api: String, _ q: [String: String]) -> URL? {
        guard var c = URLComponents(string: api) else { return nil }
        c.queryItems = (c.queryItems ?? []) + q.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return c.url
    }

    static func parseCategories(_ o: [String: Any]) -> [PluginCategory] {
        let all = ((o["class"] as? [[String: Any]]) ?? []).compactMap { c -> PluginCategory? in
            let id = PluginOut.s(c["type_id"]), name = PluginOut.s(c["type_name"], max: 30)
            guard !id.isEmpty, !name.isEmpty, !ContentFilter.isBlocked([name]) else { return nil }
            return PluginCategory(id: id, name: name)
        }
        return PluginOut.unique(all) { $0.id }
    }

    static func fetchCategories(api: String, options: CMSConnection? = nil) async throws -> [PluginCategory] {
        let o = try await CMSRequest.fetch(api, ["ac": "list"], options: options)
        return parseCategories(o)
    }

    static func parseItems(_ o: [String: Any], source: DramaSource) -> [HGSeries] {
        let all = ((o["list"] as? [[String: Any]]) ?? []).compactMap { v -> HGSeries? in
            let id = PluginOut.s(v["vod_id"]), title = PluginOut.s(v["vod_name"], max: 200)
            guard !id.isEmpty, !title.isEmpty else { return nil }
            let tags = [PluginOut.s(v["type_name"], max: 30), PluginOut.s(v["vod_class"], max: 60)].filter { !$0.isEmpty }
            guard !ContentFilter.isBlocked([title] + tags) else { return nil }
            var cover = PluginOut.s(v["vod_pic"], max: 2000)
            if cover.hasPrefix("//") { cover = "https:" + cover }
            if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst(7) }
            return HGSeries(source: source, seriesId: id, title: title, cover: cover, subtitle: PluginOut.s(v["vod_remarks"], max: 40).nilIfEmpty,
                            author: PluginOut.s(v["vod_director"], max: 60).nilIfEmpty,
                            actors: PluginOut.s(v["vod_actor"], max: 200).split(whereSeparator: { ",，/ ".contains($0) }).prefix(6).map(String.init),
                            orientation: "portrait", tags: PluginOut.unique(tags) { $0 })
        }
        return PluginOut.unique(all) { $0.id }
    }

    static func page(_ o: [String: Any], source: DramaSource, page p: Int) -> HGPage {
        let items = parseItems(o, source: source)
        let pageCount = Int(PluginOut.s(o["pagecount"])) ?? 0
        return HGPage(items: items, hasMore: !items.isEmpty && (pageCount == 0 ? items.count >= 10 : p < pageCount), nextOffset: p + 1)
    }

    /// Keep raw URL text intact, including '$' in signed URLs.
    static func lines(from: String, urls: String) -> [(name: String, eps: [(String, String)])] {
        VodMapper.lines(from, urls).map { line in
            (line.flag, line.eps.map { ($0.name, $0.play) })
        }
    }

    private static func acceptable(_ raw: String, lan: Bool) -> Bool {
        let u = TVBoxUrl.vod(raw).url
        guard let t = TVBoxUrl.target(u), t.user == nil, t.password == nil, !TVBoxNet.isLoopback(u) else { return false }
        if !lan && TVBoxNet.isPrivateAddress(u) { return false }
        return !["html", "htm", "js", "css", "jpg", "png"].contains(t.url.pathExtension.lowercased())
    }

    static func isDirect(_ raw: String) -> Bool {
        let u = TVBoxUrl.vod(raw).url
        return TVBoxEngine.resolveStreamFormat(url: u, spiderFormat: "").mime != nil || TVBoxUrl.isVideo(u)
    }

    private static func episodes(_ v: [String: Any], series: HGSeries, source: DramaSource) throws -> [HGEpisode] {
        let api = source.cmsKey.flatMap(CMSStore.site)?.api
        let lan = api.map { CMSConnection.read($0).allowLAN } ?? false
        let all = lines(from: PluginOut.s(v["vod_play_from"], max: 2000), urls: v["vod_play_url"] as? String ?? "")
        var order: [String] = []
        var labels: [String: String] = [:]
        var groups: [String: [[String: String]]] = [:]
        var seen: [String: Set<String>] = [:]
        // Preserve the primary line's order; a gap must never shift all following episodes.
        let valid = all.map { line in (name: line.name, eps: line.eps.filter { acceptable($0.1, lan: lan) }) }
        let ranked = valid.map { line in (line, line.eps.contains { isDirect($0.1) }) }
        guard let main = ranked.indices.max(by: {
            if ranked[$0].1 != ranked[$1].1 { return !ranked[$0].1 }
            return ranked[$0].0.eps.count < ranked[$1].0.eps.count
        }), !valid[main].eps.isEmpty else { throw ProviderError.unsupported("没有可用的 HTTP(S) 直链，请检查线路和该站的局域网设置") }
        let timestamp = String(Int(Date().timeIntervalSince1970))
        for index in [main] + valid.indices.filter({ $0 != main }) {
            let line = valid[index]
            var repeats: [String: Int] = [:]
            for (label, raw) in line.eps {
                let base = SourceEpisode.key(label)
                let occurrence = repeats[base, default: 0] + 1
                repeats[base] = occurrence
                let key = "\(base)|\(occurrence)"
                guard seen[key, default: []].insert(raw).inserted else { continue }
                if labels[key] == nil { labels[key] = label; order.append(key) }
                groups[key, default: []].append(["n": line.name, "u": raw, "at": timestamp])
            }
        }
        if order.count > valid[main].eps.count, order.allSatisfy({ $0.hasPrefix("#") && $0.hasSuffix("|1") }) {
            order.sort { (Int($0.dropFirst().dropLast(2)) ?? 0) < (Int($1.dropFirst().dropLast(2)) ?? 0) }
        }
        return try order.enumerated().map { i, key in
            let alts = groups[key] ?? []
            let data = try JSONSerialization.data(withJSONObject: alts)
            return HGEpisode(ep: i + 1, vid: "\(series.seriesId)#\(i)", duration: 0, title: labels[key] ?? "",
                             page: alts.first?["n"], media: String(decoding: data, as: UTF8.self))
        }
    }

    static func parseDetail(_ o: [String: Any], series s: HGSeries, source: DramaSource) throws -> HGSeriesDetail {
        guard let v = (o["list"] as? [[String: Any]])?.first else { throw ProviderError.upstream("采集站没有返回详情") }
        let title = PluginOut.s(v["vod_name"], max: 200).nonEmptyOr(s.title)
        let tags = [PluginOut.s(v["type_name"], max: 30)] + PluginOut.s(v["vod_class"], max: 80).split(separator: ",").map(String.init)
        guard !ContentFilter.isBlocked([title] + tags) else { throw ProviderError.unsupported("该内容已被过滤") }
        let eps = try episodes(v, series: s, source: source)
        var cover = PluginOut.s(v["vod_pic"], max: 2000)
        if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst(7) }
        let actors = PluginOut.s(v["vod_actor"], max: 300).split(whereSeparator: { ",，/".contains($0) }).prefix(12).map { $0.trimmingCharacters(in: .whitespaces) }
        var desc = PluginOut.s(v["vod_content"], max: 4000)
        desc = desc.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression).replacingOccurrences(of: "&nbsp;", with: " ")
        let meta = [PluginOut.s(v["vod_year"]), PluginOut.s(v["vod_area"]), PluginOut.s(v["vod_remarks"])].filter { !$0.isEmpty }.joined(separator: " · ")
        return HGSeriesDetail(source: source, seriesId: s.seriesId, title: title, cover: cover.isEmpty ? s.cover : cover,
                              desc: [meta, desc].filter { !$0.isEmpty }.joined(separator: "\n"),
                              author: PluginOut.s(v["vod_director"], max: 60).nilIfEmpty,
                              actors: PluginOut.unique(actors) { $0 },
                              onlineTime: 0, totalEps: eps.count, episodes: eps, tags: PluginOut.unique(tags.filter { !$0.isEmpty }) { $0 },
                              episodeLabel: eps.count > 1 ? "共\(eps.count)集" : "长视频")
    }

    static func streams(for ep: HGEpisode, options: CMSConnection = .init(), includeBackups: Bool = false) -> [HGStream] {
        let entries = ep.media.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [[String: String]] } ?? []
        var direct: [HGStream] = [], uncertain: [HGStream] = []
        for (i, a) in entries.enumerated() {
            guard let raw = a["u"], acceptable(raw, lan: options.allowLAN) else { continue }
            let input = TVBoxUrl.vod(raw)
            let (hls, mime) = TVBoxEngine.resolveStreamFormat(url: input.url, spiderFormat: "")
            let label = hls ? "HLS" : mime == "video/mp4" ? "MP4" : "自动"
            var headers = options.headers
            for (name, value) in input.headers where ["user-agent", "referer"].contains(name.lowercased()) {
                if value.rangeOfCharacter(from: .controlCharacters) == nil {
                    headers[name.lowercased() == "referer" ? "Referer" : "User-Agent"] = value
                }
            }
            let stream = HGStream(streamId: "cms\(i)", quality: (a["n"] ?? "线路\(i + 1)") + " · " + label,
                                  url: input.url, key: "", kind: hls ? .hls : .mp4Clear,
                                  headers: headers, format: mime, lan: options.allowLAN)
            if isDirect(raw) { direct.append(stream) } else { uncertain.append(stream) }
        }
        return includeBackups || direct.isEmpty ? direct + uncertain : direct
    }

    static func stale(_ ep: HGEpisode, now: Date = Date()) -> Bool {
        guard let media = ep.media, let items = try? JSONSerialization.jsonObject(with: Data(media.utf8)) as? [[String: String]],
              let date = items.first?["at"].flatMap(Double.init) else { return true }
        return now.timeIntervalSince1970 - date > 300
    }

    var categories: [SiteCategory] {
        let cats = CMSStore.site(site.key)?.categories ?? site.categories
        return [SiteCategory(id: "", title: "最新", path: "")] + cats.map { SiteCategory(id: $0.id, title: $0.name, path: $0.id) }
    }

    func list(_ c: SiteCategory, page p: Int) async throws -> HGPage {
        var q = ["ac": "detail", "pg": String(p)]
        if !c.id.isEmpty { q["t"] = c.id }
        let o = try await CMSRequest.fetch(site.api, q)
        // Only the unfiltered latest page carries the site-wide class list. A category
        // response can contain a partial class array and must not replace the home modules.
        if c.id.isEmpty, p == 1, case let cats = Self.parseCategories(o), !cats.isEmpty {
            let k = site.key
            await MainActor.run { CMSStore.shared.cacheCategories(k, cats) }
        }
        return Self.page(o, source: source, page: p)
    }

    func search(_ q: String, page p: Int) async throws -> HGPage {
        try await RestoredSourceSearch.gate.run {
            Self.page(try await CMSRequest.fetch(site.api, ["ac": "detail", "wd": q, "pg": String(p)]), source: source, page: p)
        }
    }

    func detail(_ s: HGSeries) async throws -> HGSeriesDetail {
        try Self.parseDetail(try await CMSRequest.fetch(site.api, ["ac": "detail", "ids": s.seriesId]), series: s, source: source)
    }

    func resolve(_ s: HGSeries, _ ep: HGEpisode) async throws -> HGResolvedVideo {
        let options = CMSConnection.read(site.api)
        var st = Self.streams(for: ep, options: options, includeBackups: true)
        if st.isEmpty || Self.stale(ep) {
            do {
                let latest = try await detail(s).episodes
                let label = SourceEpisode.key(ep.title)
                let candidates = latest.filter { label.isEmpty ? $0.vid == ep.vid : SourceEpisode.key($0.title) == label }
                // Never substitute the first of several identically named specials.
                if let match = candidates.count == 1 ? candidates.first : candidates.first(where: { $0.vid == ep.vid }) {
                    st = Self.streams(for: match, options: options, includeBackups: true)
                }
            } catch {
                try Task.checkCancellation()
                if st.isEmpty { throw error }
            }
        }
        guard let first = st.first else { throw ProviderError.unsupported("没有可播放的线路") }
        return HGResolvedVideo(vid: ep.vid, url: first.url, key: nil, duration: nil, expiresAt: nil, err: nil, streams: st)
    }
}

/// MacCMS RSS uses one <dd flag="…"> per playback line and carries pagination on <list>.
final class CMSXML: NSObject, XMLParserDelegate {
    var output: [String: Any] = [:]
    var videos: [[String: String]] = [], categories: [[String: String]] = []
    var video: [String: String]?, flags: [String] = [], urls: [String] = []
    var text = "", categoryID = "", rootSeen = false
    static let fields = ["id":"vod_id", "name":"vod_name", "pic":"vod_pic", "type":"type_name", "last":"vod_time", "note":"vod_remarks", "actor":"vod_actor", "director":"vod_director", "des":"vod_content", "year":"vod_year", "area":"vod_area", "tid":"type_id"]
    static func decode(_ data: Data) -> [String: Any]? {
        guard let xml = String(data: data, encoding: .utf8), !xml.localizedCaseInsensitiveContains("<!DOCTYPE") else { return nil }
        let delegate = CMSXML(), parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), !delegate.output.isEmpty else { return nil }
        return delegate.output
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes attrs: [String: String] = [:]) {
        if !rootSeen { rootSeen = true; guard name == "rss" else { parser.abortParsing(); return } }
        text = ""
        switch name {
        case "list": output["pagecount"] = attrs["pagecount"]
        case "ty": categoryID = attrs["id"] ?? ""
        case "video": video = [:]; flags = []; urls = []
        case "dd": flags.append(attrs["flag"] ?? "线路\(flags.count + 1)")
        default: break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, foundCDATA data: Data) { text += String(decoding: data, as: UTF8.self) }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "ty": categories.append(["type_id": categoryID, "type_name": text])
        case "class": output["class"] = categories
        case "list": output["list"] = videos
        case "dd": urls.append(text)
        case "video":
            video?["vod_play_from"] = flags.joined(separator: "$$$"); video?["vod_play_url"] = urls.joined(separator: "$$$")
            if let video { videos.append(video) }; video = nil
        default: if let key = Self.fields[name] { video?[key] = text }
        }
        text = ""
    }
}
