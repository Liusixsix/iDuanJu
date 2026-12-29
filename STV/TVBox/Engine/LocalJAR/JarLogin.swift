import Foundation

/// JavaHost owns the browser handshake and polling. Only the
/// current source's display fields cross into the native login UI.
struct JarLoginPrompt: Equatable {
    enum Drive: String, Decodable {
        case uc, quark
        var title: String { self == .uc ? "UC 浏览器" : "夸克" }
        var host: String { self == .uc ? "su.uc.cn" : "su.quark.cn" }
    }

    private struct Record: Decodable {
        let drive: String
        let time: Int64
        let signedIn: Bool?
        let seconds: Int?
        let content: String?
        let quarkCookie: String?
        let quarkServiceTicket: String?
    }

    let drive: Drive
    let url: URL
    let expires: Date

    enum Update: Equatable {
        case present(JarLoginPrompt), confirmed, complete(Drive), unsupported

        var receipt: Drive? {
            switch self {
            case .complete(let drive): return drive
            case .confirmed: return .quark
            default: return nil
            }
        }
    }

    static func decode(_ data: Data, since: Date, now: Date) -> Update? {
        var ignored: JarQuarkLogin?
        return decode(data, since: since, now: now, login: &ignored)
    }

    fileprivate static func decode(_ data: Data, since: Date, now: Date, login: inout JarQuarkLogin?) -> Update? {
        guard data.count <= 128 * 1024,
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
        let issued = Date(timeIntervalSince1970: Double(record.time) / 1000)
        guard issued >= since, issued <= now.addingTimeInterval(2) else { return nil }
        if record.signedIn == true {
            guard let drive = Drive(rawValue: record.drive) else { return nil }
            // JavaHost signals a confirmed scan before account/mobileinfo finishes.
            if drive == .quark {
                login = JarQuarkLogin(record.quarkCookie, record.quarkServiceTicket)
                if login == nil { return .confirmed }
            }
            return .complete(drive)
        }
        let expires = issued.addingTimeInterval(TimeInterval(min(180, max(0, record.seconds ?? 180))))
        guard expires > now else { return nil }
        // A plugin can write arbitrary files. Never render arbitrary links as sign-in codes.
        guard let drive = Drive(rawValue: record.drive),
              let raw = record.content, let link = validatedLink(raw, drive: drive) else { return .unsupported }
        return .present(JarLoginPrompt(drive: drive, url: link, expires: expires))
    }

    static func validatedLink(_ raw: String, drive: Drive) -> URL? {
        guard raw.utf8.count <= 2_000, raw.hasPrefix("https://" + drive.host + "/"),
              let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.host?.lowercased() == drive.host,
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.percentEncodedPath == (drive == .uc ? "/1_n0ZCv" : "/4_eMHBJ"),
              let items = parts.queryItems, Set(items.map(\.name)).count == items.count else { return nil }
        let fields = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        guard let token = fields["token"], !token.isEmpty,
              let client = fields["client_id"], (1...16).contains(client.utf8.count),
              client.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let allowed = drive == .uc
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
    enum Event: Equatable { case code(JarLoginPrompt), quarkConfirmed, quarkReady, quarkSaved, quarkUnsaved, signedIn, ended }
    typealias Observer = (Event) -> Void
    private let folder: Int32
    private let filename = "login-prompt.json"
    private let since: Date
    private let detail: Bool
    private let save: ((JarQuarkLogin) throws -> Void)?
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
         save: ((JarQuarkLogin) throws -> Void)? = nil, observe: @escaping Observer, cancel: @escaping (String) -> Void) {
        self.folder = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        self.since = since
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
           let drive = update.receipt, !detail || drive == .quark {
            var current = stat()
            if fstatat(folder, filename, &current, AT_SYMLINK_NOFOLLOW) == 0,
               current.st_ino == attrs.st_ino, current.st_dev == attrs.st_dev {
                _ = unlinkat(folder, filename, 0)
            }
        }
        return data
    }

    func poll(now: Date = Date(), final: Bool = false) {
        var login: JarQuarkLogin?
        let update = read(removeCompleted: final).flatMap {
            JarLoginPrompt.decode($0, since: since, now: now, login: &login)
        }
        lock.lock()
        guard !closed, !authenticated else { lock.unlock(); return }
        if let receipt = update?.receipt, receipt == last?.drive, let deadline = until, now <= deadline {
            // A confirmation is not a completed login. Continue reading the same
            // request, bounded even if the host only repeats the first message.
            if !confirmed { until = now.addingTimeInterval(20) }
            if case .confirmed = update {
                if !confirmed { observe(.quarkConfirmed) }
                confirmed = true
            } else {
                authenticated = true
                last = nil
                if let login, let save, receipt == .quark {
                    do {
                        try save(login)
                        saved = true
                        observe(.quarkSaved)
                    } catch {
                        observe(.quarkUnsaved)
                    }
                } else {
                    observe(receipt == .quark ? .quarkReady : .signedIn)
                }
            }
            lock.unlock()
            return
        }
        if final || confirmed { lock.unlock(); return }
        if let until, now >= until {
            lock.unlock()
            abandon("扫码已过期，请重新选择线路")
            return
        }
        // Some mixed JARs ask for an account while building their episode list.
        // A non-Quark request must never interrupt or extend that list operation.
        if detail {
            guard case .present(let prompt) = update, prompt.drive == .quark else {
                lock.unlock()
                return
            }
        }
        if case .unsupported = update {
            lock.unlock()
            abandon("该登录方式暂不支持，请切换线路")
            return
        }
        if case .present(let prompt) = update {
            let bounded = JarLoginPrompt(drive: prompt.drive, url: prompt.url,
                                         expires: min(prompt.expires, since.addingTimeInterval(180)))
            if bounded != last, bounded.expires > now {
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
