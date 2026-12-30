import XCTest
@testable import STV

final class JarLoginTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)
    private let url = "https://su.uc.cn/1_n0ZCv?token=fixture&client_id=381"

    private func record(_ drive: String = "uc", _ url: String? = nil, signedIn: Bool = false, time: Date? = nil) throws -> Data {
        var object: [String: Any] = ["drive": drive, "time": Int64((time ?? date).timeIntervalSince1970 * 1000), "seconds": 180]
        if signedIn { object["signedIn"] = true; object["ignored"] = "unused" }
        else { object["content"] = url ?? self.url }
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testOnlyFreshOfficialUCAndQuarkCodesAreAccepted() throws {
        let since = date.addingTimeInterval(-1)
        let quark = "https://su.quark.cn/4_eMHBJ?token=fixture&client_id=532"
        let ucFull = url + "&uc_param_str=&uc_biz_str=S%3Acustom%7CC%3Atitlebar_fix"
        let quarkFull = quark + "&ssb=weblogin&uc_param_str=&uc_biz_str=S%3Acustom%7COPT%3ASAREA%400%7COPT%3AIMMERSIVE%401%7COPT%3ABACK_BTN_STYLE%400"
        for (drive, value) in [("uc", url), ("quark", quark), ("uc", ucFull), ("quark", quarkFull)] {
            let data = try record(drive, value)
            guard case .present(let code) = JarLoginPrompt.decode(data, since: since, now: date) else {
                XCTFail("Missing valid prompt")
                return
            }
            XCTAssertEqual(code.drive.rawValue, drive)
            XCTAssertEqual(code.url.absoluteString, value)
            XCTAssertEqual(code.expires.timeIntervalSince(date), 180)
            XCTAssertNil(JarLoginPrompt.decode(data, since: date.addingTimeInterval(1), now: date.addingTimeInterval(1)))
            XCTAssertNil(JarLoginPrompt.decode(data, since: since, now: date.addingTimeInterval(181)))
        }
        XCTAssertEqual(JarLoginPrompt.decode(try record("unknown"), since: since, now: date), .unsupported)
        XCTAssertNil(JarLoginPrompt.decode(try record("unknown"), since: since, now: date.addingTimeInterval(200)))
        for address in [url + "&token=x", url + "&next=external", url + "&ssb=weblogin",
                        url.replacingOccurrences(of: "1_n", with: "%31_n"), "https://su.uc.cn.example/1_n0ZCv?token=x", "http://su.uc.cn/1_n0ZCv?token=x",
                        "https://user@su.uc.cn/1_n0ZCv?token=x", "file:///private/test", "https://su.uc.cn/other?token=x", quark] {
            XCTAssertEqual(JarLoginPrompt.decode(try record("uc", address), since: since, now: date), .unsupported)
        }
        XCTAssertNil(JarLoginPrompt.decode(Data(repeating: 0, count: 140_000), since: since, now: date))
    }

    func testAtomicReplacementAndCompletionDoNotExposeAccount() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("login-prompt.json")
        var events: [JarLoginWatch.Event] = []
        let watch = JarLoginWatch(folder: dir, since: date.addingTimeInterval(-1), observe: { events.append($0) }, cancel: { _ in XCTFail() })
        try record(time: date.addingTimeInterval(-10)).write(to: path, options: .atomic)
        watch.poll(now: date)
        XCTAssertTrue(events.isEmpty)
        try record().write(to: path, options: .atomic)
        watch.poll(now: date)
        watch.poll(now: date)
        XCTAssertEqual(events.count, 1)
        try record("quark", signedIn: true).write(to: path, options: .atomic)
        watch.poll(now: date)
        XCTAssertEqual(events.count, 1)
        try record(signedIn: true).write(to: path, options: .atomic)
        watch.poll(now: date)
        XCTAssertEqual(events.last, .confirmed(.uc))
        watch.close()
        watch.close()
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events.last, .ended)
        XCTAssertEqual(watch.remainingMs, 0)
    }

    func testExpiredPromptAndManualCancellationStopOnlyOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("login-prompt.json")
        try record().write(to: path, options: .atomic)
        var failures: [String] = []
        for expired in [false, true] {
            let watch = JarLoginWatch(folder: dir, since: date.addingTimeInterval(-1), observe: { _ in }, cancel: { failures.append($0) })
            watch.poll(now: date)
            if expired { watch.poll(now: date.addingTimeInterval(181)) }
            watch.abandon()
            watch.abandon()
            XCTAssertEqual(watch.remainingMs, 0)
        }
        XCTAssertEqual(failures.count, 2)
        XCTAssertTrue(failures[0].contains("取消"))
        XCTAssertTrue(failures[1].contains("过期"))
    }

    func testOnlyCurrentSignInReceiptIsRemovedWhenRequestFinishes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("login-prompt.json")
        for current in [false, true] {
            let watch = JarLoginWatch(folder: dir, since: Date().addingTimeInterval(-5), observe: { _ in }, cancel: { _ in })
            try record(signedIn: true, time: Date().addingTimeInterval(current ? 0 : -120)).write(to: path, options: .atomic)
            watch.requestFinished()
            XCTAssertEqual(FileManager.default.fileExists(atPath: path.path), !current)
        }
    }

    func testNoFollowingLoginFileSymlinks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("elsewhere")
        try record().write(to: source)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("login-prompt.json"), withDestinationURL: source)
        let watch = JarLoginWatch(folder: dir, since: date.addingTimeInterval(-1), observe: { _ in XCTFail() }, cancel: { _ in XCTFail() })
        watch.poll(now: date)
        watch.requestFinished()
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("login-prompt.json").path))
    }

    func testDistinguishJarSourceFailuresWithoutExposingURLs() throws {
        for (code, message, hint) in [
            ("source_network", "Network request to test.invalid failed: UnknownHostException", "域名"),
            ("source_network", "Connection refused 127.0.0.1:6678", "本机服务"),
            ("source_empty", "", "有效内容"),
            ("source_http", "server response", "HTTP 202"),
            ("", "StringIndexOutOfBoundsException: Range [0, -1)", "解析站点"),
            ("", "Child processes are unavailable on Apple mobile platforms", "外部程序")
        ] {
            let raw = RT.json(["errorCode": code, "error": message + " https://private.invalid", "status": 202])
            XCTAssertThrowsError(try LocalJarHost.decode(raw)) {
                XCTAssertTrue($0.localizedDescription.contains(hint))
                XCTAssertFalse($0.localizedDescription.contains("invalid"))
            }
        }
    }

    func testErrorsAndTimeoutBudgets() throws {
        let site = TVBoxSite(key: "a", name: "站点", type: 3, api: "csp_Test")
        XCTAssertEqual(LocalJarOperation.request.watchdogMs(site), 17_000)
        XCTAssertEqual(LocalJarOperation.browse.watchdogMs(site), 95_000)
        XCTAssertEqual(LocalJarOperation.initialize.watchdogMs(site), 125_000)
        for (message, hint) in [("The plugin returned no content", "有效内容"), ("SocketTimeoutException", "超时"),
                                ("android.app.Activity.getWindow()", "安卓"), ("login required", "登录"),
                                ("https://example.invalid/private", "解析失败")] {
            XCTAssertThrowsError(try LocalJarHost.decode(#"{"error":"\#(message)"}"#)) {
                XCTAssertTrue($0.localizedDescription.contains(hint))
                XCTAssertFalse($0.localizedDescription.contains("private"))
            }
        }
    }

    func testDetailsAndPlaybackPassQueuedRefreshesButKeepTheirOrder() async throws {
        let gate = JarRequestGate(2)
        let events = ["批量搜索", "首页", "详情", "分类", "播放"].map { expectation(description: $0) }
        try await gate.run(interactive: false) {
            // Keep one slot occupied throughout; releasing the other must admit exactly one waiter.
            let jobs = try await gate.run(interactive: true) {
                var tasks: [Task<Void, Error>] = []
                for (i, event) in events.enumerated() {
                    tasks.append(Task {
                        try await gate.run(interactive: i != 0, priority: i == 2 || i == 4) { event.fulfill() }
                    })
                    for _ in 0..<200 {
                        if await gate.waiterCount == tasks.count { break }
                        try await Task.sleep(nanoseconds: 5_000_000)
                    }
                    let count = await gate.waiterCount
                    XCTAssertEqual(count, tasks.count)
                }
                return tasks
            }
            for job in jobs { try await job.value }
        }
        await fulfillment(of: [2, 4, 1, 3, 0].map { events[$0] }, timeout: 2, enforceOrder: true)
    }

    func testOneSiteCannotHoldBothSlotsWhileASecondSiteOpens() async throws {
        let gate = JarRequestGate(2, waitMs: 300)
        let events = ["另一站", "详情", "分类"].map { expectation(description: $0) }
        let jobs = try await gate.run(interactive: true, site: "a") {
            var tasks: [Task<Void, Error>] = []
            for i in [2, 1] {
                tasks.append(Task {
                    try await gate.run(interactive: true, priority: i == 1, site: "a") { events[i].fulfill() }
                })
                for _ in 0..<100 {
                    if await gate.waiterCount == tasks.count { break }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                let waiting = await gate.waiterCount
                XCTAssertEqual(waiting, tasks.count)
            }
            try await gate.run(interactive: true, priority: true, site: "b") { events[0].fulfill() }
            return tasks
        }
        for task in jobs { try await task.value }
        await fulfillment(of: events, timeout: 2, enforceOrder: true)
    }

    func testSessionPrioritizesOnlyQueuedJarWorkAndSkipsBusyWarmup() async throws {
        final class Stub: Spider {
            let release = DispatchSemaphore(value: 0)
            func interrupt() { release.signal() }
        }
        for kind in [SiteKind.jar, .cmsJson] {
            let stub = Stub()
            let session = SpiderSession("离线", kind: kind, create: { stub })
            defer { stub.release.signal(); session.close() }
            try await session.callIfIdle(500, "预热") { _ in XCTFail("Cold session ran speculative work") }
            XCTAssertFalse(session.ready)
            let started = expectation(description: "First call running")
            let done = expectation(description: "First call finished")
            let running = Task {
                try await session.call(5_000, "首页") { _ in
                    started.fulfill()
                    XCTAssertEqual(stub.release.wait(timeout: .now() + 4), .success)
                    done.fulfill()
                }
            }
            await fulfillment(of: [started], timeout: 2)
            try await session.callIfIdle(500, "预热") { _ in XCTFail("Busy session ran speculative work") }
            let events = ["分类", "详情", "首页刷新", "播放"].map { expectation(description: $0) }
            var jobs: [Task<Void, Error>] = []
            for (i, event) in events.enumerated() {
                jobs.append(Task {
                    try await session.call(1_000, "测试", priority: i == 1 || i == 3) { _ in event.fulfill() }
                })
                for _ in 0..<200 where session.waiterCount != jobs.count {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                XCTAssertEqual(session.waiterCount, jobs.count)
            }
            stub.release.signal()
            try await running.value
            for job in jobs { try await job.value }
            let order = kind == .jar ? [1, 3, 0, 2] : [0, 1, 2, 3]
            await fulfillment(of: [done] + order.map { events[$0] }, timeout: 2, enforceOrder: true)
            var visits = 0
            try await session.callIfIdle(1_000, "预热") { _ in visits += 1 }
            XCTAssertEqual(visits, kind == .jar ? 1 : 0)
        }
    }

    func testInteractiveWaitIsBoundedAndCancellationReleasesQueue() async throws {
        let gate = JarRequestGate(1, waitMs: 80)
        let entered = expectation(description: "slow search acquired")
        let hold = Task {
            try await gate.run(interactive: false) {
                entered.fulfill()
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        do {
            try await gate.run(interactive: true) { XCTFail("queued request ran") }
            XCTFail("timeout expected")
        } catch is SpiderTimeout {}
        let queued = Task { try await gate.run(interactive: false) { XCTFail("cancelled request ran") } }
        queued.cancel()
        do { try await queued.value; XCTFail() } catch is CancellationError {}
        hold.cancel()
        _ = try? await hold.value
        let result = try await gate.run(interactive: true) { 1 }
        XCTAssertEqual(result, 1)
    }
}

extension JarLoginTests {
    private typealias Drive = JarLoginPrompt.Drive
    private var providers: [(Drive, String, String, [String: String])] {
        [
            (.uc, "uc", url, ["ucCookie": "__pus=fixture; uid=test"]),
            (.baidu, "baidu", "https://passport.baidu.com/v2/api/qrcode?sign=fixture&traceid=1", ["baiduCookie": "BDUSS=fixture; STOKEN=mock"]),
            (.aliyun, "aliyun", "https://passport.aliyundrive.com/qrcodeCheck.htm?lgToken=fixture&appName=aliyun_drive", ["token": "fixtureABC123"]),
            (.pan115, "pan115", "https://115.com/scan/dg-0123456789abcdef0123456789abcdef", ["pan115Cookie": "UID=test; CID=one; SEID=two"])
        ]
    }

    func testDriveMenusAndCodeBoundaries() throws {
        for (provider, name, raw, _) in providers {
            XCTAssertEqual(Drive.menu("登录" + provider.title), provider)
            XCTAssertEqual(Drive.menu(provider.title + "扫码登录"), provider)
            XCTAssertEqual(Drive.menu(name), provider)
            let validate: (String) -> URL? = { value in
                provider == .baidu ? JarLoginPrompt.baiduImage(value) : JarLoginPrompt.validatedLink(value, drive: provider)
            }
            let accepted = try XCTUnwrap(validate(raw))
            let host = try XCTUnwrap(accepted.host)
            XCTAssertNil(validate(raw.replacingOccurrences(of: host, with: host + ".example.org")))
            XCTAssertNil(validate(raw.replacingOccurrences(of: host, with: "user@" + host)))
            XCTAssertNil(validate(raw + "&redirect=https://example.org"))
            XCTAssertNil(validate(raw + "#other"))
            XCTAssertNil(validate(raw + "?next=unsupported"))
            for drive in Drive.allCases where drive != provider {
                XCTAssertNil(JarLoginPrompt.validatedLink(raw, drive: drive))
            }
        }
        for label in ["退出夸克", "百度搜索", "阿里云盘配置", "UC注销", "其他云盘", "1151"] {
            XCTAssertNil(Drive.menu(label))
        }
        let image = "passport.baidu.com/v2/api/qrcode?sign=fixture"
        for prefix in ["https://", "https:////", "//", ""] {
            XCTAssertEqual(JarLoginPrompt.baiduImage(prefix + image)?.absoluteString, "https://" + image)
        }
        for bad in ["http://" + image, "https://" + image + "&sign=repeat",
                    "https://passport.baidu.com/v2/api/qrcode", "https://passport.baidu.com/channel/unicast?sign=fixture"] {
            XCTAssertNil(JarLoginPrompt.baiduImage(bad))
        }
        XCTAssertNil(JarLoginPrompt.validatedLink("https://" + image, drive: .baidu))
        XCTAssertNotNil(JarLoginPrompt.validatedLink("https://wappass.baidu.com/wp/?qrlogin&sign=fixture", drive: .baidu))
        XCTAssertNotNil(JarLoginPrompt.validatedLink("https://passport.aliyundrive.com/qrcodeCheck.htm?ck=X%2By&t=34", drive: .aliyun))
        XCTAssertNil(JarLoginPrompt.validatedLink("https://passport.aliyundrive.com/qrcodeCheck.htm?ck=1&ck=2", drive: .aliyun))
        XCTAssertNotNil(JarLoginPrompt.validatedLink("http://115.com/scan/dg-0123456789abcdef0123456789abcdef", drive: .pan115))
        XCTAssertNil(JarLoginPrompt.validatedLink("https://115.com/scan/dg-abcd", drive: .pan115))
    }

    func testFreshDetailAndPlaybackReceiptsKeepOnlyCurrentDriveFields() throws {
        for detail in [true, false] {
            for (drive, name, raw, fields) in providers {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: dir) }
                let path = dir.appendingPathComponent("login-prompt.json")
                let now = Date()
                let stamp = Int64(now.timeIntervalSince1970 * 1000)
                func write(_ fields: [String: Any], time: Int64? = nil) throws {
                    var record: [String: Any] = ["drive": name, "time": time ?? stamp]
                    record.merge(fields) { $1 }
                    try JSONSerialization.data(withJSONObject: record).write(to: path, options: .atomic)
                }
                var events = [JarLoginWatch.Event]()
                var saved = [JarDriveLogin]()
                let watch = JarLoginWatch(folder: dir, since: now.addingTimeInterval(-1), detail: detail,
                                          save: { saved.append($0) }, observe: { events.append($0) }, cancel: { _ in XCTFail() })
                try write(["signedIn": true, "token": "ignored"])
                watch.poll()
                XCTAssertTrue(events.isEmpty)
                try write([drive == .baidu ? "image" : "content": raw])
                watch.poll()
                guard case .code(let code) = events.first else { return XCTFail("No code for \(drive)") }
                XCTAssertEqual(code.drive, drive)
                XCTAssertEqual(code.remoteImage, drive == .baidu)
                try write(["signedIn": true, "drive": "quark", "quarkCookie": "offline", "quarkServiceTicket": "x"])
                watch.poll()
                try write(["signedIn": true], time: stamp - 500)
                watch.poll()
                XCTAssertEqual(events.count, 1)
                XCTAssertTrue(saved.isEmpty)
                if drive == .uc {
                    try write(["signedIn": true])
                    watch.poll()
                    XCTAssertEqual(events.last, .confirmed(.uc))
                    XCTAssertFalse(watch.saved)
                }
                var receipt: [String: Any] = ["signedIn": true, "quarkCookie": "ignored", "quarkServiceTicket": "unused"]
                if drive == .baidu && detail {
                    receipt["baiduCookie"] = "BDUSS="
                    receipt["wexPreferences"] = ["Wex_baidu_cookie": try XCTUnwrap(fields["baiduCookie"]), "Wex_ucpan_cookie": "__pus=ignored"]
                } else if drive == .pan115 {
                    receipt["wexPreferences"] = ["Wex_pan115_cookie": try XCTUnwrap(fields["pan115Cookie"]), "Wex_baidu_cookie": "BDUSS=unused", "Wex_setting": "ignored"]
                } else {
                    for (key, value) in fields { receipt[key] = value }
                }
                try write(receipt)
                watch.requestFinished()
                XCTAssertEqual(saved.count, 1)
                XCTAssertEqual(saved.first?.drive, drive)
                XCTAssertEqual(saved.first?.fields, fields)
                XCTAssertEqual(Array(events.suffix(2)), [.saved(drive), .ended])
                XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
            }
        }
    }

    func testMalformedOrPartialCredentialsAreNeverReused() throws {
        for (drive, key, values) in [
            (Drive.uc, "ucCookie", ["other=__pus=abc", "__pus=", "__pus=a; __pus=b", "__pus=test\n"]),
            (.baidu, "baiduCookie", ["PTOKEN=abc", "BDUSS= ; STOKEN=b", "BDUSS=test\r"]),
            (.aliyun, "token", ["", "a-b", "xx\n", "中文", String(repeating: "x", count: 32_769)]),
            (.pan115, "pan115Cookie", ["UID=one; CID=two", "UID=1; CID=2; SEID="])
        ] {
            for value in values { XCTAssertNil(JarDriveLogin(drive: drive, fields: [key: value])) }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("login-prompt.json")
        let since = date.addingTimeInterval(-1)
        var events = [JarLoginWatch.Event]()
        var cancelled = 0
        let watch = JarLoginWatch(folder: dir, since: since, save: { _ in XCTFail() },
                                  observe: { events.append($0) }, cancel: { _ in cancelled += 1 })
        try record().write(to: path, options: .atomic)
        watch.poll(now: date)
        try record(signedIn: true).write(to: path, options: .atomic)
        watch.poll(now: date)
        watch.poll(now: date.addingTimeInterval(21))
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(Array(events.suffix(2)), [.confirmed(.uc), .ended])
        XCTAssertFalse(watch.saved)
    }
}
