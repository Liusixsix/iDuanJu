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
        XCTAssertEqual(events.last, .signedIn)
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
