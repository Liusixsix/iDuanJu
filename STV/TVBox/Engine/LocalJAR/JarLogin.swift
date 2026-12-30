import Foundation

/// Only import the current provider's fields. In particular, Wex preferences
/// can contain credentials for other accounts and unrelated plugin options.
struct JarDriveLogin: Equatable {
    typealias Drive = JarLoginPrompt.Drive
    let drive: Drive
    let fields: [String: String]

    init?(drive: Drive, fields: [String: String]) {
        self.drive = drive
        func cookie(_ key: String, requiring required: Set<String>) -> [String: String]? {
            guard let raw = fields[key], raw.utf8.count <= 32 * 1024,
                  raw.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            var found = Set<String>()
            for part in raw.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(pair[0]).trimmed
                guard required.contains(name) else { continue }
                guard pair.count == 2, !String(pair[1]).trimmed.isEmpty, found.insert(name).inserted else { return nil }
            }
            return required == found ? [key: raw] : nil
        }
        let approved: [String: String]?
        switch drive {
        case .quark:
            guard let value = JarQuarkLogin(fields["quarkCookie"], fields["quarkServiceTicket"]) else { return nil }
            approved = ["quarkCookie": value.quarkCookie, "quarkServiceTicket": value.quarkServiceTicket]
        case .uc: approved = cookie("ucCookie", requiring: ["__pus"])
        case .baidu: approved = cookie("baiduCookie", requiring: ["BDUSS"])
        case .pan115: approved = cookie("pan115Cookie", requiring: ["UID", "CID", "SEID"])
        case .aliyun:
            guard let token = fields["token"], (1...32_768).contains(token.utf8.count),
                  token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
            approved = ["token": token]
        }
        guard let approved else { return nil }
        self.fields = approved
    }
}

struct JarLoginPrompt: Equatable {
    enum Drive: String, Codable, CaseIterable {
        case quark, uc, baidu, aliyun, pan115

        var title: String {
            switch self {
            case .quark: return "夸克"
            case .uc: return "UC 浏览器"
            case .baidu: return "百度网盘"
            case .aliyun: return "阿里云盘"
            case .pan115: return "115 网盘"
            }
        }

        static func provider(_ key: String) -> Self? {
            switch key.lowercased() {
            case "quark": return .quark
            case "uc", "ucpan": return .uc
            case "baidu", "baidupan": return .baidu
            case "aliyun", "ali", "alipan", "aliyundrive": return .aliyun
            case "pan115", "115", "115pan": return .pan115
            default: return nil
            }
        }

        static func menu(_ label: String) -> Self? {
            guard label.utf8.count <= 120 else { return nil }
            var name = label.lowercased().filter { !$0.isWhitespace }
            for word in ["扫码登录", "扫码登陆", "登录", "登陆", "授权"] {
                if name.hasPrefix(word) { name.removeFirst(word.count); break }
                if name.hasSuffix(word) { name.removeLast(word.count); break }
            }
            switch name {
            case "夸克", "夸克网盘", "夸克云盘", "夸克浏览器", "夸父", "夸父网盘", "夸父云盘",
                 "quark网盘", "quark云盘": return .quark
            case "uc网盘", "uc云盘", "uc浏览器", "优汐", "优汐网盘", "优汐云盘": return .uc
            case "百度", "百度云", "百度云盘", "百度网盘", "嘟嘟网盘", "嘟嘟云盘": return .baidu
            case "阿里", "阿里云", "阿里云盘", "阿里网盘": return .aliyun
            case "115网盘", "115云盘", "115生活": return .pan115
            default: return provider(name)
            }
        }
    }

    private struct Record: Decodable {
        let drive: String
        let time: Int64
        let signedIn: Bool?
        let seconds: Int?
        let content: String?
        let image: String?
        let quarkCookie: String?
        let quarkServiceTicket: String?
        let ucCookie: String?
        let baiduCookie: String?
        let pan115Cookie: String?
        let token: String?
        let wexPreferences: [String: String]?

        func login(for drive: Drive) -> JarDriveLogin? {
            // Some plugins also emit an empty top-level cookie. Validate each
            // candidate independently, without mixing fields from two accounts.
            func cookie(_ key: String, _ value: String?, _ preference: String) -> JarDriveLogin? {
                for candidate in [value, wexPreferences?[preference]].compactMap({ $0 }) {
                    if let account = JarDriveLogin(drive: drive, fields: [key: candidate]) { return account }
                }
                return nil
            }
            switch drive {
            case .quark:
                guard let quarkCookie, let quarkServiceTicket else { return nil }
                return JarDriveLogin(drive: drive, fields: ["quarkCookie": quarkCookie, "quarkServiceTicket": quarkServiceTicket])
            case .uc: return cookie("ucCookie", ucCookie, "Wex_ucpan_cookie")
            case .baidu: return cookie("baiduCookie", baiduCookie, "Wex_baidu_cookie")
            case .pan115: return cookie("pan115Cookie", pan115Cookie, "Wex_pan115_cookie")
            case .aliyun:
                guard let token else { return nil }
                return JarDriveLogin(drive: drive, fields: ["token": token])
            }
        }
    }

    let drive: Drive
    let url: URL
    let expires: Date
    var remoteImage = false
    var issued: Date? = nil

    enum Update: Equatable {
        case present(JarLoginPrompt), confirmed(Drive), complete(Drive), unsupported

        var receipt: Drive? {
            switch self {
            case .complete(let drive), .confirmed(let drive): return drive
            default: return nil
            }
        }
    }

    static func decode(_ data: Data, since: Date, now: Date) -> Update? {
        var ignored: JarDriveLogin?
        return decode(data, since: since, now: now, login: &ignored)
    }

    fileprivate static func decode(_ data: Data, since: Date, now: Date, login: inout JarDriveLogin?) -> Update? {
        guard data.count <= 128 * 1024,
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
        let issued = Date(timeIntervalSince1970: Double(record.time) / 1000)
        guard issued >= since, issued <= now.addingTimeInterval(2) else { return nil }
        if record.signedIn == true {
            guard let drive = Drive.provider(record.drive) else { return nil }
            login = record.login(for: drive)
            // UC and Quark send an early scan notification before mobileinfo.
            if (drive == .quark || drive == .uc), login == nil, record.wexPreferences == nil {
                return .confirmed(drive)
            }
            return .complete(drive)
        }
        let expires = issued.addingTimeInterval(TimeInterval(min(180, max(0, record.seconds ?? 180))))
        guard expires > now else { return nil }
        guard let drive = Drive.provider(record.drive) else { return .unsupported }
        if drive == .baidu, let image = record.image, let url = baiduImage(image) {
            return .present(.init(drive: drive, url: url, expires: expires, remoteImage: true, issued: issued))
        }
        guard let raw = record.content, let link = validatedLink(raw, drive: drive) else { return .unsupported }
        return .present(.init(drive: drive, url: link, expires: expires, issued: issued))
    }

    // A plugin can write arbitrary files. Reject other hosts, redirects and
    // duplicate parameters. The image endpoint is never a client handoff URL.
    private static func parse(_ raw: String, host: String, path: String, allowHTTP: Bool = false)
        -> (URL, [String: String])? {
        guard raw.utf8.count <= 2_000,
              raw.hasPrefix("https://\(host)/") || (allowHTTP && raw.hasPrefix("http://\(host)/")),
              !raw.contains("\\"), raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: raw), url.host == host, url.user == nil, url.password == nil,
              url.port == nil, url.fragment == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.percentEncodedPath == path else { return nil }
        var fields = [String: String]()
        for item in parts.queryItems ?? [] {
            let value = item.value ?? ""
            guard fields[item.name] == nil, value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            fields[item.name] = value
        }
        return (url, fields)
    }

    private static func validParameters(_ fields: [String: String], allowed: Set<String>) -> Bool {
        fields.allSatisfy { key, value in
            allowed.contains(key) && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || "-_.~+=/".utf8.contains($0)
            }
        }
    }

    static func baiduImage(_ address: String) -> URL? {
        var raw = address
        if raw.hasPrefix("https:////") { raw.removeFirst("https://".count) }
        if raw.hasPrefix("//") { raw = "https:" + raw }
        if raw.hasPrefix("passport.baidu.com/") { raw = "https://" + raw }
        guard let (url, fields) = parse(raw, host: "passport.baidu.com", path: "/v2/api/qrcode"),
              fields["sign"]?.isEmpty == false,
              validParameters(fields, allowed: ["sign", "traceid", "lp", "qrloginfrom", "tpl", "apiver", "tt", "gid", "type", "size", "v", "t"]) else { return nil }
        return url
    }

    static func validatedLink(_ raw: String, drive: Drive) -> URL? {
        guard raw.utf8.count <= 2_000 else { return nil }
        switch drive {
        case .pan115:
            let prefix = "/scan/dg-"
            guard let path = URLComponents(string: raw)?.percentEncodedPath, path.hasPrefix(prefix),
                  path.dropFirst(prefix.count).count == 32, path.dropFirst(prefix.count).allSatisfy(\.isHexDigit),
                  let (url, _) = parse(raw, host: "115.com", path: path, allowHTTP: true), url.query == nil else { return nil }
            return url
        case .baidu:
            guard let (url, fields) = parse(raw, host: "wappass.baidu.com", path: "/wp/"),
                  fields["qrlogin"] != nil, fields["sign"]?.isEmpty == false,
                  validParameters(fields, allowed: ["qrlogin", "sign", "client_id", "tpl", "lp", "qrloginfrom", "traceid", "gid", "tt", "t"]) else { return nil }
            return url
        case .aliyun:
            guard let (url, fields) = parse(raw, host: "passport.aliyundrive.com", path: "/qrcodeCheck.htm"),
                  fields["ck"]?.isEmpty == false || fields["lgToken"]?.isEmpty == false || fields["code"]?.isEmpty == false,
                  validParameters(fields, allowed: ["ck", "lgToken", "t", "appName", "appEntrance", "fromSite", "code", "lang", "qrCode", "bizParams", "isMobile", "version"]) else { return nil }
            return url
        case .uc, .quark: break
        }
        let uc = drive == .uc
        guard let (url, fields) = parse(raw, host: uc ? "su.uc.cn" : "su.quark.cn", path: uc ? "/1_n0ZCv" : "/4_eMHBJ"),
              let token = fields["token"], !token.isEmpty, let client = fields["client_id"],
              (1...16).contains(client.utf8.count), client.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let allowed = uc
            ? ["uc_param_str": "", "uc_biz_str": "S:custom|C:titlebar_fix"]
            : ["ssb": "weblogin", "uc_param_str": "", "uc_biz_str": "S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0"]
        for (key, value) in fields where key != "client_id" && key != "token" {
            guard allowed[key] == value else { return nil }
        }
        return url
    }
}

/// One watch per live player request. There is no global directory scan and no
/// replay after restart. The file is atomically replaced by the embedded host.
final class JarLoginWatch {
    typealias Drive = JarLoginPrompt.Drive
    enum Event: Equatable {
        case code(JarLoginPrompt), confirmed(Drive), ready(Drive), saved(Drive), unsaved(Drive), ended
    }
    typealias Observer = (Event) -> Void
    private let folder: Int32
    private let filename = "login-prompt.json"
    private let since: Date
    private var latest: Date
    private let detail: Bool
    private let save: ((JarDriveLogin) throws -> Void)?
    private let observe: Observer
    private let cancel: (String) -> Void
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var last: JarLoginPrompt?
    private var until: Date?
    private var closed = false
    private var confirmed = false
    private var authenticated = false
    private(set) var saved = false // read after requestFinished joins the last poll
    private var failure: String?

    init(folder: URL, since: Date = Date(), detail: Bool = false,
         save: ((JarDriveLogin) throws -> Void)? = nil, observe: @escaping Observer, cancel: @escaping (String) -> Void) {
        self.folder = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        self.since = since
        self.latest = since
        self.detail = detail
        self.save = save
        self.observe = observe
        self.cancel = cancel
    }

    deinit { if folder >= 0 { _ = Darwin.close(folder) } }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tvbox.jar.prompt", qos: .utility))
        t.setEventHandler { [weak self] in self?.poll() }
        t.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(400), leeway: .milliseconds(60))
        lock.lock()
        defer { lock.unlock() }
        t.resume()
        if closed || timer != nil { t.cancel() } else { timer = t }
    }

    private func read(removeCompleted: Bool = false) -> Data? {
        guard folder >= 0 else { return nil }
        let fd = openat(folder, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var attrs = stat()
        guard fstat(fd, &attrs) == 0, (attrs.st_mode & S_IFMT) == S_IFREG,
              attrs.st_size > 0, attrs.st_size <= 128 * 1024 else { return nil }
        guard let data = try? handle.read(upToCount: 128 * 1024 + 1) else { return nil }
        // The host can include account fields in its final notification. Remove only
        // this request's notification after JNI returns, preserving the plugin's own store.
        if removeCompleted, let update = JarLoginPrompt.decode(data, since: since, now: Date()),
           update.receipt != nil {
            var current = stat()
            if fstatat(folder, filename, &current, AT_SYMLINK_NOFOLLOW) == 0,
               current.st_ino == attrs.st_ino, current.st_dev == attrs.st_dev {
                _ = unlinkat(folder, filename, 0)
            }
        }
        return data
    }

    func poll(now: Date = Date(), final: Bool = false) {
        lock.lock()
        // Always remove the final receipt, even if the user cancelled the request.
        let data = read(removeCompleted: final)
        guard !closed, !authenticated else { lock.unlock(); return }
        var login: JarDriveLogin?
        let update = data.flatMap {
            JarLoginPrompt.decode($0, since: latest, now: now, login: &login)
        }
        if let receipt = update?.receipt, receipt == last?.drive, let deadline = until, now <= deadline {
            // A confirmation is not a completed login. Continue reading the same
            // request, bounded even if the host only repeats the first message.
            if !confirmed { until = now.addingTimeInterval(20) }
            if case .confirmed = update {
                if !confirmed { observe(.confirmed(receipt)) }
                confirmed = true
            } else {
                authenticated = true
                last = nil
                if let login, let save {
                    do {
                        try save(login)
                        saved = true
                        observe(.saved(receipt))
                    } catch {
                        observe(.unsaved(receipt))
                    }
                } else {
                    observe(.ready(receipt))
                }
            }
            lock.unlock()
            return
        }
        if final { lock.unlock(); return }
        if let until, now >= until {
            let message = confirmed ? "登录确认超时，请重新选择线路" : "扫码已过期，请重新选择线路"
            lock.unlock()
            abandon(message)
            return
        }
        if confirmed { lock.unlock(); return }
        // Unsupported login prompts in a mixed detail must not interrupt the list.
        if detail, case .unsupported = update { lock.unlock(); return }
        if case .unsupported = update {
            lock.unlock()
            abandon("该登录方式暂不支持，请切换线路")
            return
        }
        if case .present(let prompt) = update, last == nil || last?.drive == prompt.drive {
            let bounded = JarLoginPrompt(drive: prompt.drive, url: prompt.url,
                                         expires: min(prompt.expires, since.addingTimeInterval(180)),
                                         remoteImage: prompt.remoteImage, issued: prompt.issued)
            if bounded != last, bounded.expires > now {
                latest = prompt.issued ?? since
                last = bounded
                until = bounded.expires
                observe(.code(bounded))
            }
        }
        lock.unlock()
    }

    var remainingMs: Int {
        lock.lock(); defer { lock.unlock() }
        guard !closed, let until else { return 0 }
        return max(0, Int(until.timeIntervalSinceNow * 1000))
    }

    var reason: String? {
        lock.lock(); defer { lock.unlock() }
        return failure
    }

    func abandon(_ reason: String = "已取消网盘登录，请切换线路") {
        if finish(reason) { cancel(reason) }
    }

    func close() { _ = finish(nil) }

    func requestFinished() {
        // The final account marker may land less than one timer tick before JNI returns.
        poll(final: true)
        close()
    }

    private func finish(_ reason: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        closed = true
        failure = reason
        timer?.cancel()
        timer = nil
        if last != nil || authenticated { observe(.ended) }
        last = nil
        return true
    }
}
