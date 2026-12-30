import Foundation

/// Ids of the iOS contract: the site is the `DramaSource` (`tvb.<uid>` / `tvl.<uid>`), so series ids are the bare `vod_id`
/// (live: the list's uid), episodes are `<vod_id>#<line>#<index>` and channels `<uid>#<index>`.
enum TVBoxId {
    static func episode(_ id: String, _ line: Int, _ index: Int) -> String { "\(id)#\(line)#\(index)" }
    static func channel(_ uid: String, _ index: Int) -> String { "\(uid)#\(index)" }

    struct Ep: Equatable { let id: String; let line: Int; let index: Int }

    /// The vod id may itself contain `#`.
    static func parseEpisode(_ vid: String) -> Ep? {
        guard let b = vid.range(of: "#", options: [.literal, .backwards]),
              let a = vid.range(of: "#", options: [.literal, .backwards], range: vid.startIndex..<b.lowerBound),
              let line = Int(vid[a.upperBound..<b.lowerBound]), let index = Int(vid[b.upperBound...]), line >= 0, index >= 0 else { return nil }
        return Ep(id: String(vid[..<a.lowerBound]), line: line, index: index)
    }

    static func liveIndex(_ vid: String) -> Int { Int(vid.substringAfterLast("#", "")) ?? -1 }
}

struct VodCategory: Hashable, Identifiable {
    let id: String
    let name: String
}

struct VodFilter: Hashable, Identifiable {
    struct Option: Hashable { let name: String; let value: String }
    let key: String
    let name: String
    let initial: String
    let options: [Option]
    var id: String { key }
}

/// One card of a list. `folder`: opens a nested list (`vod_tag=folder`); `action`: handled by the spider's `action`.
struct VodItem: Hashable, Identifiable {
    let uid: String
    let vodId: String
    let title: String
    let cover: String
    let remark: String
    var tags: [String] = []
    var folder = false
    var action = ""
    var landscape = false
    var id: String { "\(uid):\(vodId):\(action)" }

    var series: HGSeries {
        HGSeries(source: .tvbox(uid), seriesId: vodId, title: title, cover: cover, subtitle: remark.nilIfEmpty, orientation: landscape ? "landscape" : "portrait", tags: tags)
    }
}

struct VodHome: Equatable {
    var categories: [VodCategory] = []
    var filters: [String: [VodFilter]] = [:]
    var items: [VodItem] = []
}

struct VodPage: Equatable {
    var items: [VodItem]
    var page: Int
    var hasMore: Bool
}

/// TVBox result JSON → app models; the content filter is applied to everything that leaves here.
enum VodMapper {
    static func s(_ v: Any?, _ max: Int = 300) -> String { String(J.str(v).trimmed.prefix(max)) }

    static func root(_ text: String, _ what: String) throws -> JSONObject {
        if text.trimmed.isEmpty { return JSONObject() }
        guard let o = LenientJson.objectOrNull(text) else { throw ProviderError.upstream("站点返回的\(what)不是 JSON") }
        return o
    }

    private static let breaks = TVBoxRegex("<br\\s*/?>|</p>", .caseInsensitive)
    private static let tags = TVBoxRegex("<[^>]+>")
    private static let blankLines = TVBoxRegex("\n{2,}")

    static func plain(_ html: String) -> String {
        var t = html
        if t.contains("<") { t = tags.replace(breaks.replace(t) { _ in "\n" }) { _ in "" } }
        if t.contains("&") {
            for (k, v) in [("&nbsp;", " "), ("&amp;", "&"), ("&quot;", "\""), ("&lt;", "<"), ("&gt;", ">"), ("&#39;", "'")] { t = t.replacingOccurrences(of: k, with: v) }
        }
        t = t.replacingOccurrences(of: "\u{3000}", with: " ")
        if t.contains(where: \.isNewline) {
            t = t.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { String($0).trimmed }.joined(separator: "\n")
            t = blankLines.replace(t) { _ in "\n" }
        }
        return t.trimmed
    }

    /// `keep`: category names the config wants, in that order.
    static func home(_ o: JSONObject, _ uid: String, _ keep: [String], _ fix: (String) -> String) -> VodHome {
        var seen = Set<String>()
        var all: [VodCategory] = []
        for case let e as JSONObject in J.arr(o["class"]) {
            let id = s(e["type_id"], 2000), name = plain(s(e["type_name"], 40))
            if id.isEmpty || name.isEmpty || ContentFilter.isBlocked([name]) || !seen.insert(id).inserted { continue }
            all.append(VodCategory(id: id, name: name))
        }
        let picked = keep.compactMap { n in all.first { $0.name == n } }
        var f: [String: [VodFilter]] = [:]
        if let fs = o.optJSONObject("filters") {
            for k in fs.keys {
                let list = filters(fs[k])
                if !list.isEmpty { f[k] = list }
            }
        }
        return VodHome(categories: picked.isEmpty ? all : picked, filters: f, items: items(o, uid, fix))
    }

    private static func filters(_ v: Any?) -> [VodFilter] {
        let rows: [Any] = v is JSONObject ? [v as Any] : J.arr(v)
        var known = Set<String>()
        return rows.compactMap { e -> VodFilter? in
            guard let o = e as? JSONObject else { return nil }
            let options = J.arr(o["value"]).compactMap { x -> VodFilter.Option? in
                guard let p = x as? JSONObject else { return nil }
                let n = s(p["n"], 40)
                return n.isEmpty || ContentFilter.isBlocked([n]) ? nil : VodFilter.Option(name: n, value: s(p["v"], 400))
            }
            let key = s(o["key"], 80)
            if key.isEmpty || options.isEmpty || !known.insert(key).inserted { return nil }
            return VodFilter(key: key, name: s(o["name"], 20).nonEmptyOr(key), initial: s(o["init"], 400), options: options)
        }
    }

    static func items(_ o: JSONObject, _ uid: String, _ fix: (String) -> String) -> [VodItem] {
        func ratio(_ x: JSONObject?) -> Double { x.map { J.double($0["ratio"]) } ?? 0 }
        let pageRatio = ratio(o.optJSONObject("style"))
        var out: [VodItem] = []
        var known = Set<String>()
        for case let v as JSONObject in J.arr(o["list"]) {
            let id = J.str(v["vod_id"]).trimmed, title = plain(s(v["vod_name"], 200)), action = v.string("action")
            if (id.isEmpty && action.isEmpty) || title.isEmpty { continue }
            let tags = [s(v["type_name"], 30), s(v["vod_class"], 60)].filter { !$0.isEmpty }
            if ContentFilter.isBlocked([title] + tags) { continue }
            let own = ratio(v.optJSONObject("style"))
            let item = VodItem(uid: uid, vodId: id, title: title, cover: fix(s(v["vod_pic"], 4000)), remark: plain(s(v["vod_remarks"], 60)), tags: tags,
                               folder: s(v["vod_tag"], 20) == "folder" || !v.isNull("cate"), action: action, landscape: (own > 0 ? own : pageRatio) > 1.1)
            // sites repeat entries
            if known.insert(item.id + "|" + title).inserted { out.append(item) }
        }
        return out
    }

    static func page(_ o: JSONObject, _ uid: String, _ page: Int, _ fix: (String) -> String) -> VodPage {
        let count = J.int(o["pagecount"])
        return VodPage(items: items(o, uid, fix), page: page, hasMore: !(o.optJSONArray("list") ?? []).isEmpty && (count <= 0 || page < count))
    }

    struct Episode: Equatable { let name: String; let play: String }
    struct Line: Equatable { let flag: String; let eps: [Episode] }

    /// `vod_play_from` / `vod_play_url` → lines; blank names get a number, a single unnamed episode is "正片".
    static func lines(_ from: String, _ url: String) -> [Line] {
        let names = from.pieces("$$$")
        var out: [Line] = []
        for (i, chunk) in url.pieces("$$$").enumerated() {
            let raw = chunk.pieces("#").map(\.trimmed).filter { !$0.isEmpty }
            var eps: [Episode] = []
            for (j, e) in raw.enumerated() {
                let split = TVBoxUrl.isHttp(e) ? nil : e.firstIndex(of: "$")
                let name = split.map { String(e[..<$0]).trimmed } ?? ""
                let play = split.map { String(e[e.index(after: $0)...]).trimmed } ?? e
                if play.isEmpty { continue }
                eps.append(Episode(name: name.nonEmptyOr(raw.count == 1 ? "正片" : "第\(j + 1)集"), play: play))
            }
            if eps.isEmpty { continue }
            out.append(Line(flag: (i < names.count ? names[i].trimmed : "").nonEmptyOr("线路\(i + 1)"), eps: eps))
        }
        return out
    }

    private static let separators = TVBoxRegex("[,，/、]|\\s{2,}")

    // Match provider labels, not arbitrary substrings of titles or numeric line numbers.
    private static let drive = TVBoxRegex(#"(^|[^\p{L}\p{N}])(优汐|夸父|夸克|阿里|天翼|迅雷|百度|UC|Quark|Aliyun(?:Drive)?|Alipan|PikPak|Xunlei|Baidu|123Pan|115Pan)(?=$|[^\p{L}]|线路|资源|分享|高清|超清|蓝光|原画|(?:智|原|无限)(?:[0-9]+|$))"#, .caseInsensitive)
    private static let direct = TVBoxRegex(#"直连|直链|直播放|(^|[^a-z0-9])(hls|m3u8|mp4|direct)(?![a-z])"#, .caseInsensitive)
    private static let plainLabel = TVBoxRegex(#"^(?:直连|直链|直播放|direct|hls|m3u8|mp4)(?:[ _-]*[0-9]+)?$"#, .caseInsensitive)
    private static let interactiveURL = TVBoxRegex(#"quark|aliyundrive|alipan|pan\.|drive\.|115\.com|123pan|xunlei|/proxy|/login|/auth|/share"#, .caseInsensitive)

    /// Stricter than a ranking hint. Never probe the address or bypass playerContent.
    static func confirmedDirect(flag: String, id: String) -> Bool {
        guard plainLabel.test(flag), !id.contains("|"), !id.contains("#"), !id.contains("\\"),
              TVBoxUrl.isVideo(id), let target = TVBoxUrl.target(id),
              target.user == nil, target.password == nil, target.host.contains("."),
              !TVBoxNet.isLoopback(id), !TVBoxNet.isPrivateAddress(id), !interactiveURL.test(id) else { return false }
        return ["mp4", "m3u8", "mkv", "flv", "mpd", "webm", "mov", "m4v"].contains(target.url.pathExtension.lowercased())
    }

    // The smart variant asks for a playable rendition; the original may require
    // a separate download URL. Never change line IDs or the flag passed to Java.
    private static let smart = TVBoxRegex(#"(?:智能|智|转码)(?=\d|$|[ -])"#)
    private static func cloudRank(_ name: String) -> Int {
        guard JarQuark.matches(name) else { return 5 }
        return smart.test(name) ? 3 : 4
    }

    private static func jarPriority(_ line: Line) -> Int {
        let name = line.flag
        if name.contains("扫码") || name.contains("需登录") { return cloudRank(name) }
        if line.eps.allSatisfy({ e in
            let url = TVBoxUrl.vod(e.play).url
            return TVBoxUrl.isHttp(url) && TVBoxUrl.isVideo(url)
        }) { return 0 }
        if JarQuark.matches(name) { return cloudRank(name) }
        if name.contains("网盘") || name.contains("云盘") || drive.test(name) || (name.trimmed != "115" && JarQuark.drive(for: name) != nil) { return 5 }
        return direct.test(name) ? 1 : 2
    }

    /// Order the player's existing failover candidates without invoking any of them.
    /// History stores a position in the default line, so only an equivalent episode
    /// sequence can replace it. The player matches other lines by title on failure.
    private static func jarOrder(_ lines: [Line], _ scores: JarLineStats.Scores) -> [Int] {
        let ranks = lines.map(jarPriority)
        // A successful cloud resolve may still need a scan. Keep the original
        // cloud boundary, and let untested alternatives beat repeated empty replies.
        let keys = lines.indices.map { i -> (Int, Int, Int, Int, Int, Int) in
            let score = scores.isEmpty ? nil : scores[JarLineStats.key(i, lines[i].flag)]
            let group = ranks[i] >= 3 ? 1 : 0
            if let score, score.stable {
                let rate = score.successes * 100 / score.attempts
                let latency = Int(score.duration * 4 / Double(score.successes))
                return (group, 0, -rate, latency, ranks[i], i)
            }
            return (group, score?.unreliable == true ? 2 : 1, 0, 0, ranks[i], i)
        }
        var order = lines.indices.sorted { keys[$0] < keys[$1] }
        // Preserve the order between providers. For unscored variants of the
        // same drive, offer the smart stream before the original download.
        var slots = [JarLoginPrompt.Drive: [Int]]()
        for (position, index) in order.enumerated() where ranks[index] == 5 && keys[index].1 == 1 {
            if let provider = JarQuark.drive(for: lines[index].flag) {
                slots[provider, default: []].append(position)
            }
        }
        for positions in slots.values where positions.count > 1 {
            let variants = positions.map { order[$0] }
            let preferred = variants.filter { smart.test(lines[$0].flag) }
            guard !preferred.isEmpty else { continue }
            let other = variants.filter { !smart.test(lines[$0].flag) }
            for (position, index) in zip(positions, preferred + other) { order[position] = index }
        }
        guard order.first != 0 else { return order }
        let original = lines[0].eps.map { SourceEpisode.key($0.name) }
        let preferred = order.firstIndex { index in
            if index == 0 { return true }
            let candidate = lines[index].eps
            guard candidate.count == original.count else { return false }
            if candidate.count == 1, !original[0].hasPrefix("#"), !SourceEpisode.key(candidate[0].name).hasPrefix("#") { return true }
            return candidate.indices.allSatisfy { SourceEpisode.key(candidate[$0].name) == original[$0] }
        }
        if let preferred, preferred > 0 {
            let first = order.remove(at: preferred)
            order.insert(first, at: 0)
        }
        return order
    }

    // JARs can supply thousands of opaque episode IDs. Quote the flag once per
    // line, then copy ordinary IDs byte-for-byte, retaining the same JSON wire format.
    private static func jarMedia(_ prefix: String, _ id: String) -> String {
        if id.utf8.contains(where: { $0 < 0x20 || $0 == 0x22 || $0 == 0x5c }) {
            return prefix + JSONObject.quote(id) + "}"
        }
        return prefix + "\"" + id + "\"}"
    }

    static func detail(_ o: JSONObject, _ uid: String, _ id: String, _ site: TVBoxSite,
                       scores: JarLineStats.Scores = [:], _ fix: (String) -> String) throws -> HGSeriesDetail {
        guard let v = J.arr(o["list"]).first as? JSONObject else {
            if site.kind == .jar {
                throw LocalJarHost.sourceFailure(o, site: site.name, stage: "详情", fallback: "没有返回影片详情，请更换站点")
            }
            throw ProviderError.upstream(o.string("msg").nonEmptyOr("站点没有返回详情"))
        }
        let title = plain(s(v["vod_name"], 200))
        var seen = Set<String>()
        var tags: [String] = []
        let classes = s(v["vod_class"], 80).components(separatedBy: CharacterSet(charactersIn: ",/ "))
        for t in [s(v["type_name"], 30)] + classes {
            let tag = t.trimmed
            if !tag.isEmpty, seen.insert(tag).inserted { tags.append(tag) }
        }
        if ContentFilter.isBlocked([title] + tags) { throw TVBoxError("该内容已被过滤") }
        let all = lines(v.string("vod_play_from"), v.string("vod_play_url"))
        if all.isEmpty { throw TVBoxError("站点没有给出播放列表") }
        // The server's original line index remains the identity used by history and manual picks.
        let order = site.kind == .jar && all.count > 1 ? jarOrder(all, scores) : Array(all.indices)
        let play = order.map { li in
            let l = all[li]
            let prefix = site.kind == .jar ? "{\"f\":" + JSONObject.quote(l.flag) + ",\"id\":" : nil
            return HGPlayLine(id: String(li), name: l.flag, episodes: l.eps.enumerated().map { i, e in
                let media = prefix.map { jarMedia($0, e.play) } ?? JSONObject().put("f", l.flag).put("id", e.play).toString()
                return HGEpisode(ep: i + 1, vid: TVBoxId.episode(id, li, i), duration: 0, title: e.name, page: l.flag, media: media)
            })
        }
        func people(_ k: String, _ n: Int) -> [String] {
            var seen = Set<String>()
            return Array(separators.replace(plain(s(v[k], 400))) { _ in "\n" }.pieces("\n").map(\.trimmed).filter { !$0.isEmpty && $0 != "未知" && seen.insert($0).inserted }.prefix(n))
        }
        var known = Set<String>()
        let meta = [s(v["vod_year"], 20), s(v["vod_area"], 40), s(v["vod_lang"], 20), plain(s(v["vod_remarks"], 60))].filter { !$0.isEmpty && known.insert($0).inserted }.joined(separator: " · ")
        let eps = play[0].episodes
        return HGSeriesDetail(source: .tvbox(uid), seriesId: id, title: title, cover: fix(s(v["vod_pic"], 4000)),
                              desc: [meta, plain(s(v["vod_content"], 6000))].filter { !$0.isEmpty }.joined(separator: "\n"),
                              author: people("vod_director", 3).joined(separator: " / ").nilIfEmpty, actors: people("vod_actor", 16), onlineTime: 0,
                              totalEps: eps.count, episodes: eps, tags: tags, episodeLabel: eps.count > 1 ? "共\(eps.count)集" : "长视频", lines: play)
    }

    private static let scripted = TVBoxRegex("(?:^|&)do=(js|py)(?:&|$)")

    /// `proxy://do=…` and hard-coded `127.0.0.1:9978` addresses → the running local proxy.
    static func localProxy(_ u: String, _ port: Int, _ siteKey: String) -> String {
        if u.hasPrefix("proxy://") {
            let q = String(u.dropFirst(8))
            let need = scripted.test(q) && !q.contains("siteKey=")
            return "http://127.0.0.1:\(port)/proxy?\(q)" + (need ? "&siteKey=" + GoURL.queryEscape(siteKey) : "")
        }
        if port == 9978 { return u }
        return u.replacingOccurrences(of: "http://127.0.0.1:9978/proxy", with: "http://127.0.0.1:\(port)/proxy").replacingOccurrences(of: "http://localhost:9978/proxy", with: "http://127.0.0.1:\(port)/proxy")
    }
}
