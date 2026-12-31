import XCTest
@testable import STV

final class LocalJarTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zero-tests-" + UUID().uuidString)
    private let site = TVBoxSite(key: "local", name: "离线", type: 3, api: "csp_Offline", ext: "测试")
    private let id = UUID().uuidString
    private var config: TVBoxConfig { TVBoxConfig(spider: "https://sample.invalid/test.jar", sites: [site]) }
    private var repo: RepoRuntime { RepoRuntime(id, "offline", config, trusted: true, allowPrivate: false) }

    override func tearDown() {
        LocalJarAuthorization.setAllowed(false, for: id, config: config)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func make(_ host: LocalJarHost, _ http: TVBoxHttp, _ source: RepoRuntime? = nil) throws -> Spider {
        try host.spider(site: site, jar: config.spider, repo: source ?? repo, http: http, uid: "u", port: { 9978 })
    }

    func testHomeOverlayPreservesOnlyTheMatchingConverter() {
        let changed = String(repeating: "a", count: 64)
        XCTAssertEqual(JarConversionCache.converterHostID(changed, splitMarker: changed),
                       "59a4a1406fddcc9d8d46a48af52bf4105f8160ae300d4249f63261688f30f087")
        XCTAssertEqual(JarConversionCache.converterHostID(changed, splitMarker: nil), changed)
        XCTAssertEqual(JarConversionCache.converterHostID(changed, splitMarker: String(repeating: "b", count: 64)), changed)
    }

    func testColdVMStartsOnceAlongsideArchiveAndNeverOnGrantAlone() throws {
        let entered = DispatchSemaphore(value: 0), downloading = DispatchSemaphore(value: 0)
        let boot = expectation(description: "One process-wide launch")
        boot.assertForOverFulfill = true
        let ready = DispatchSemaphore(value: 0)
        let startup = JarVMStartup {
            boot.fulfill()
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertGreaterThanOrEqual(Thread.current.stackSize, 8 << 20)
            entered.signal()
            XCTAssertEqual(downloading.wait(timeout: .now() + 3), .success)
            ready.signal()
            return true
        }
        let host = LocalJarHost(directory: directory, startup: startup) { _ in
            XCTAssertEqual(ready.wait(timeout: .now()), .success)
            return #"{"result":{}}"#
        }
        let http = JarFixture.Stub { _ in
            downloading.signal()
            XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
            startup.begin()
            return JarFixture.jar()
        }
        XCTAssertThrowsError(try make(host, http))
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        let spider = try make(host, http)
        XCTAssertTrue(startup.isIdle)
        try spider.start(ext: "")
        startup.begin()
        try startup.wait(check: {})
        wait(for: [boot], timeout: 2)
        XCTAssertEqual(http.requests.count, 1)
    }

    func testWarmupRunsNoSiteAndCancelledWaiterLeavesVMForNextRequest() throws {
        let release = DispatchSemaphore(value: 0)
        let startup = JarVMStartup { release.wait(timeout: .now() + 3) == .success }
        let http = JarFixture.Stub { _ in JarFixture.jar() }
        var calls = 0
        let host = LocalJarHost(directory: directory, startup: startup) { _ in
            calls += 1
            return #"{"result":{}}"#
        }
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        startup.begin()
        XCTAssertTrue(http.requests.isEmpty)
        var checks = 0
        XCTAssertThrowsError(try startup.wait {
            checks += 1
            if checks > 1 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(calls, 0)
        release.signal()
        try make(host, http).start(ext: "")
        XCTAssertEqual(calls, 1)
    }

    func testFailedVMAndRevokedGrantNeverEnterPlugin() throws {
        for revoked in [false, true] {
            let attempted = expectation(description: "No JVM retry")
            attempted.assertForOverFulfill = true
            let startup = JarVMStartup {
                attempted.fulfill()
                return revoked
            }
            let host = LocalJarHost(directory: directory.appendingPathComponent(UUID().uuidString), startup: startup) { _ in
                XCTFail("Plugin entered")
                return ""
            }
            LocalJarAuthorization.setAllowed(true, for: id, config: config)
            let http = JarFixture.Stub { [self] _ in
                if revoked { LocalJarAuthorization.setAllowed(false, for: id, config: config) }
                return JarFixture.jar()
            }
            XCTAssertThrowsError(try make(host, http).start(ext: ""))
            if !revoked { XCTAssertThrowsError(try make(host, http).start(ext: "")) }
            wait(for: [attempted], timeout: 2)
        }
    }

    func testGrantRequiredBeforeDownloadingAndCheckedAgainForEveryCall() throws {
        var count = 0
        let host = LocalJarHost(directory: directory) { _ in count += 1; return #"{"result":{}}"# }
        let http = JarFixture.Stub { _ in JarFixture.jar() }
        XCTAssertThrowsError(try make(host, http))
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        XCTAssertThrowsError(try make(host, http, RepoRuntime(id, "R", config, trusted: false, allowPrivate: false)))
        XCTAssertTrue(http.requests.isEmpty)
        let spider = try make(host, http)
        try spider.start(ext: "")
        XCTAssertEqual(count, 1)
        LocalJarAuthorization.setAllowed(false, for: id, config: config)
        XCTAssertThrowsError(try spider.homeContent(filter: true))
        XCTAssertEqual(count, 1)
    }

    func testSameURLWithNewBytesRequiresExplicitReauthorization() throws {
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        let a = directory.appendingPathComponent("contentA.jar")
        let b = directory.appendingPathComponent("contentB.jar")
        try LocalJarAuthorization.verify(repo, source: config.spider, file: a)
        XCTAssertThrowsError(try LocalJarAuthorization.verify(repo, source: config.spider, file: b))
        LocalJarAuthorization.setAllowed(false, for: id, config: config)
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        try LocalJarAuthorization.verify(repo, source: config.spider, file: b)
    }

    func testWarmthFollowsSharedRuntimeOrPrivateSessionAndReopensOnlyOnce() throws {
        // Add a zero-length entry to the inert class fixture. Both local offsets
        // and directory lengths fit in one byte for these two tiny entries.
        func standalone(_ name: String) -> Data {
            let first = JarFixture.jar(), second = JarFixture.jar(name, payload: [])
            let a = Int(first[first.count - 6]), b = Int(second[second.count - 6])
            var zip = first.prefix(a) + second.prefix(b)
            zip += first[a..<(first.count - 22)]
            let secondDirectory = zip.count
            zip += second[b..<(second.count - 22)]
            zip[secondDirectory + 42] = UInt8(a)
            let size = zip.count - a - b
            zip += Data([80, 75, 5, 6, 0, 0, 0, 0, 2, 0, 2, 0, UInt8(size), 0, 0, 0, UInt8(a + b), 0, 0, 0, 0, 0])
            return zip
        }
        for marker in ["", "assets/ftyguard_v8.so", "assets/ftyguard-v8.so"] {
            let bytes = marker.isEmpty ? JarFixture.jar() : standalone(marker)
            LocalJarAuthorization.setAllowed(true, for: id, config: config)
            let http = JarFixture.Stub { _ in bytes }
            var starts = 0
            let host = LocalJarHost(directory: directory.appendingPathComponent(UUID().uuidString)) { raw in
                let input = try XCTUnwrap(LenientJson.objectOrNull(raw))
                let params = try XCTUnwrap(input.optJSONObject("params"))
                XCTAssertEqual(params.keys, ["_warm"])
                XCTAssertEqual(params["_warm"] as? Bool, true)
                starts += 1
                return #"{"result":{}}"#
            }
            let spiders = try ["a", "b", "c"].map { uid -> LocalJarSpider in
                let spider = try LocalJarSpider(host, repo, site, config.spider, http, uid, { 9978 })
                try spider.start(ext: site.ext)
                return spider
            }
            try spiders[1].prepareIfEvicted()
            XCTAssertEqual(starts, 3)
            try spiders[0].prepareIfEvicted()
            try spiders[0].prepareIfEvicted()
            let expected = marker.isEmpty ? 3 : 4
            XCTAssertEqual(starts, expected)
            host.forgetWarmth()
            try spiders[1].prepareIfEvicted()
            try spiders[0].prepareIfEvicted()
            XCTAssertEqual(starts, expected + 2, "Reopening a sibling cannot restore an old session")
            XCTAssertEqual(http.requests.count, 1)
        }
    }

    func testEarlyPollNeedsLatestDetailWarmRuntimeAndCurrentAccount() throws {
        struct Empty: JarQuarkVault.Storage {
            func read(_ scope: JarQuarkVault.Scope) -> Data? { nil }
            func write(_ data: Data, to scope: JarQuarkVault.Scope) { XCTFail() }
            func remove(_ scope: JarQuarkVault.Scope) {}
            func jars(_ service: String) -> [String] { [] }
        }
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let vault = JarQuarkVault(storage: Empty(), defaults: defaults)
        var jar = ""
        let host = LocalJarHost(directory: directory, vault: vault, prepareActivity: true) { raw in
            let input = try XCTUnwrap(LenientJson.objectOrNull(raw))
            jar = URL(fileURLWithPath: input.string("jar")).deletingPathExtension().lastPathComponent
            let params = try XCTUnwrap(input.optJSONObject("params"))
            if params.has("_warm") { return #"{"result":{}}"# }
            XCTAssertEqual(Set(params.keys), ["ids", "_detailRevision"], "Should not poll or play")
            XCTAssertEqual(params.string("_detailRevision"), String(JarQuarkSession.revision(for: self.id)))
            if params.string("ids") == "fail" { return #"{"error":"failed"}"# }
            return #"{"result":{"list":[{"vod_play_from":"夸克","vod_play_url":"第一集$abc"}]}}"#
        }
        let spider = try XCTUnwrap(make(host, JarFixture.Stub { _ in JarFixture.jar() }) as? LocalJarSpider)
        try spider.start(ext: "")
        try spider.preparePlaybackIfNeeded(detail: "a")
        _ = try spider.detailContent(ids: ["a"])
        _ = try spider.detailContent(ids: ["b"])
        try spider.preparePlaybackIfNeeded(detail: "a")
        XCTAssertThrowsError(try spider.detailContent(ids: ["fail"]))
        try spider.preparePlaybackIfNeeded(detail: "b")
        _ = try spider.detailContent(ids: ["b"])
        JarQuarkSession.invalidate(id)
        try spider.preparePlaybackIfNeeded(detail: "b")
        _ = try spider.detailContent(ids: ["c"])
        host.forgetWarmth()
        try spider.preparePlaybackIfNeeded(detail: "c")
        try spider.prepareIfEvicted()
        try spider.preparePlaybackIfNeeded(detail: "c")
        _ = try spider.detailContent(ids: ["d"])
        try vault.logout(.init(repoID: id, jar: jar))
        try spider.preparePlaybackIfNeeded(detail: "d")
        LocalJarAuthorization.setAllowed(false, for: id, config: config)
        XCTAssertThrowsError(try spider.preparePlaybackIfNeeded(detail: "d"))
        XCTAssertThrowsError(try spider.prepareIfEvicted())
    }

    func testOnlyClearlyDirectMediaSkipsActivityAndAlwaysCallsPlayer() throws {
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        var polls = 0, plays = 0
        let host = LocalJarHost(directory: directory, prepareActivity: true) { raw in
            let params = try XCTUnwrap(LenientJson.objectOrNull(raw)?.optJSONObject("params"))
            if params.has("_warm") { return #"{"result":{}}"# }
            if params.has("spiderUI") {
                polls += 1
                return #"{"result":{"ui":{},"notices":[]}}"#
            }
            XCTAssertTrue(params.has("play"))
            XCTAssertEqual(params["_direct"] as? Bool, plays == 0 ? true : nil)
            XCTAssertEqual(params["_detailRevision"] as? String,
                           plays == 0 ? String(JarQuarkSession.revision(for: self.id)) : nil)
            plays += 1
            return #"{"result":{"url":"https://example.invalid/resolved.mp4","parse":0}}"#
        }
        let spider = try XCTUnwrap(make(host, JarFixture.Stub { _ in JarFixture.jar() }) as? LocalJarSpider)
        try spider.start(ext: "")
        let video = "https://cdn.example/film.M3U8?sign=a"
        let result = try spider.play(flag: "直连1", id: video, detail: "a")
        XCTAssertTrue(result.contains("resolved.mp4"))
        XCTAssertEqual(polls, 0)
        let uncertain = [("夸克", video), ("未知", video), ("直连", "opaque"), ("网盘直连", video),
                         ("直连", "https://cdn.example/page?file=a.mp4"), ("直连", "https://pan.quark.cn/a.mp4")]
        for (index, item) in uncertain.enumerated() {
            host.forgetWarmth()
            _ = try spider.play(flag: item.0, id: item.1, detail: "a")
            XCTAssertEqual(polls, index + 1)
        }
        XCTAssertEqual(plays, uncertain.count + 1)
    }

    func testFailedEarlyPollRetriesOnPlayAndOnlyReusesSuccessfulActivity() throws {
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        var polls = 0, plays = 0
        let host = LocalJarHost(directory: directory, prepareActivity: true) { raw in
            let params = try XCTUnwrap(LenientJson.objectOrNull(raw)?.optJSONObject("params"))
            if params.has("_warm") { return #"{"result":{}}"# }
            if params.has("ids") { return #"{"result":{"list":[{"vod_play_from":"夸克","vod_play_url":"第一集$abc"}]}}"# }
            if let ui = params.optJSONObject("spiderUI") {
                XCTAssertEqual(ui.string("kind"), "poll")
                polls += 1
                return polls == 1 ? #"{"error":"failed"}"# : #"{"result":{"ui":{},"notices":[]}}"#
            }
            XCTAssertEqual(params.string("play"), "abc")
            plays += 1
            return #"{"result":{"url":"https://example.invalid/1.m3u8"}}"#
        }
        let spider = try XCTUnwrap(make(host, JarFixture.Stub { _ in JarFixture.jar() }) as? LocalJarSpider)
        try spider.start(ext: "")
        _ = try spider.detailContent(ids: ["a"])
        XCTAssertThrowsError(try spider.preparePlaybackIfNeeded(detail: "a"))
        try spider.preparePlaybackIfNeeded(detail: "a")
        XCTAssertEqual(polls, 1)
        XCTAssertEqual(plays, 0)
        for _ in 0..<2 { _ = try spider.play(flag: "夸克", id: "abc", detail: "a") }
        XCTAssertEqual(polls, 2)
        XCTAssertEqual(plays, 2)
        host.forgetWarmth()
        _ = try spider.play(flag: "夸克", id: "abc", detail: "a")
        XCTAssertEqual(polls, 3)
    }

    func testHostProtocolWithInertArchive() throws {
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        var requests = [[String: Any]]()
        let host = LocalJarHost(directory: directory) { raw in
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            requests.append(input)
            let params = try XCTUnwrap(input["params"] as? [String: Any])
            if params["play"] != nil { return #"{"result":"{\"url\":\"https://test.invalid/1.m3u8\"}"}"# }
            return #"{"result":{"list":[]}}"#
        }
        let spider = try make(host, JarFixture.Stub { _ in JarFixture.jar() })
        try spider.start(ext: site.ext)
        XCTAssertEqual(try spider.homeContent(filter: true), #"{"list":[]}"#)
        _ = try spider.categoryContent(tid: "2", pg: "3", filter: true, extend: ["year": "2024"])
        _ = try spider.searchContent(key: "中文", quick: false, pg: "4")
        _ = try spider.detailContent(ids: ["海"])
        XCTAssertEqual(try spider.playerContent(flag: "线路", id: "1", vipFlags: []), #"{"url":"https://test.invalid/1.m3u8"}"#)
        _ = try spider.action("settings")
        XCTAssertEqual(Set(requests.compactMap { $0["request"] as? String }).count, 7)
        XCTAssertEqual(Set(requests.compactMap { $0["session"] as? String }).count, 1)
        for body in requests {
            for key in ["cache", "runtimeCache", "jar"] {
                let path = try XCTUnwrap(body[key] as? String)
                XCTAssertTrue(path.hasPrefix(directory.path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            }
            XCTAssertEqual(body["api"] as? String, site.api)
            XCTAssertEqual(body["ext"] as? String, site.ext)
        }
        let p = try requests.map { try XCTUnwrap($0["params"] as? [String: Any]) }
        guard p.count == 7 else { return XCTFail("Wrong number of JavaHost calls") }
        let deadlines = try requests.prefix(6).map { try XCTUnwrap($0["deadline"] as? Int) }
        XCTAssertEqual(deadlines, [90, 90, 90, 15, 15, 15], "warm, home, category, search, detail, play")
        XCTAssertEqual(p[0]["_warm"] as? Bool, true)
        XCTAssertTrue(p[1].isEmpty)
        XCTAssertEqual(p[2] as? [String: String], ["t": "2", "pg": "3", "filters": #"{"year":"2024"}"#])
        XCTAssertEqual(p[3] as? [String: String], ["wd": "中文", "pg": "4"])
        XCTAssertEqual(p[4]["ids"] as? String, "海")
        XCTAssertEqual(p[5] as? [String: String], ["detailID": "海", "flag": "线路", "play": "1"])
        XCTAssertEqual(p[6]["spiderAction"] as? String, "settings")
    }

    func testExtendedColdTimeoutDoesNotDelayFailedInteractiveRequests() throws {
        var slow = site
        slow.timeoutMs = 120_000
        let custom = TVBoxConfig(spider: config.spider, sites: [slow])
        let runtime = RepoRuntime(id, "offline", custom, trusted: true, allowPrivate: false)
        LocalJarAuthorization.setAllowed(true, for: id, config: custom)
        var deadlines: [Int] = []
        let host = LocalJarHost(directory: directory) { raw in
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            deadlines.append(try XCTUnwrap(input["deadline"] as? Int))
            let params = try XCTUnwrap(input["params"] as? [String: Any])
            if params["_warm"] != nil { return #"{"result":"{}"}"# }
            if params["play"] != nil { return #"{"result":{"url":"https://test.invalid/1.m3u8"}}"# }
            return #"{"result":{"list":[{"vod_id":"1","vod_name":"示例"}]}}"#
        }
        let spider = try host.spider(site: slow, jar: custom.jarOf(slow), repo: runtime,
                                     http: JarFixture.Stub { _ in JarFixture.jar() }, uid: "u", port: { 9978 })
        try spider.start(ext: slow.ext)
        _ = try spider.homeContent(filter: true)
        _ = try spider.categoryContent(tid: "2", pg: "1", filter: true, extend: [:])
        _ = try spider.searchContent(key: "示例", quick: false, pg: "1")
        _ = try spider.detailContent(ids: ["1"])
        _ = try spider.playerContent(flag: "线路", id: "1", vipFlags: [])
        XCTAssertEqual(deadlines, [120, 120, 120, 20, 20, 20])
    }

    func testMissingListsAndPluginErrorsAreNotEmptySearchResults() throws {
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        // The Java host can return a successful envelope containing an error from the spider.
        var envelope = #"{"result":"{}"}"#
        let host = LocalJarHost(directory: directory) { _ in envelope }
        let spider = try make(host, JarFixture.Stub { _ in JarFixture.jar() })
        try spider.start(ext: site.ext)
        func home() throws -> String { try spider.homeContent(filter: true) }
        func category() throws -> String { try spider.categoryContent(tid: "1", pg: "1", filter: true, extend: [:]) }
        func search() throws -> String { try spider.searchContent(key: "示例", quick: false, pg: "1") }

        for reply in [#"{"result":"{}"}"#, #"{"result":"{\"error\":\"站点不可用\"}"}"#,
                      #"{"result":{"code":403,"msg":"请求失败"}}"#, #"{"result":{"list":"invalid"}}"#] {
            envelope = reply
            XCTAssertThrowsError(try home(), reply)
            XCTAssertThrowsError(try category(), reply)
            XCTAssertThrowsError(try search(), reply)
        }
        envelope = #"{"result":{"class":[{"type_id":"1","type_name":"示例分类"}]}}"#
        XCTAssertTrue(try home().contains("示例分类"))
        XCTAssertThrowsError(try category())
        XCTAssertThrowsError(try search())
        envelope = #"{"result":"{\"list\":[{\"vod_id\":\"1\",\"vod_name\":\"示例\"}]}"}"#
        XCTAssertTrue(try home().contains("示例"))
        XCTAssertTrue(try category().contains("示例"))
        XCTAssertTrue(try search().contains("示例"))
        envelope = #"{"result":{"list":[],"errorCode":"source_network","error":true,"message":"UnknownHostException"}}"#
        XCTAssertThrowsError(try home()) { XCTAssertTrue($0.localizedDescription.contains("域名")) }
        XCTAssertThrowsError(try category()) { XCTAssertTrue($0.localizedDescription.contains("域名")) }
        envelope = #"{"result":"{\"list\":[]}"}"#
        XCTAssertEqual(try category(), #"{"list":[]}"#)
        XCTAssertEqual(try search(), #"{"list":[]}"#)
    }

    func testJarDetailErrorKeepsTheCauseWithoutShowingTheAddress() throws {
        let object = JSONObject(["list": [], "message": "UnknownHostException https://private.invalid"])
        XCTAssertThrowsError(try VodMapper.detail(object, "u", "detail", site, { $0 })) {
            XCTAssertTrue($0.localizedDescription.contains("域名"))
            XCTAssertFalse($0.localizedDescription.contains("private.invalid"))
        }
    }

    #if !targetEnvironment(simulator)
    /// The device test uses only the offline fixture compiled from Fixtures/local-jar/Offline.java.
    func testDeviceRuntimeRunsOfflineFixture() async throws {
        try XCTSkipUnless(LocalJarHost.isAvailable, LocalJarHost.unavailableReason)
        let file = try XCTUnwrap(Bundle(for: Self.self).resourceURL).appendingPathComponent("Fixtures/local-jar/Offline.jar")
        let bytes = try Data(contentsOf: file)
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        let spider = try make(LocalJarHost(directory: directory), JarFixture.Stub { _ in bytes })
        let session = SpiderSession("离线示例", kind: .jar, create: { spider }, begin: { try $0.start(ext: "") })
        defer { session.close() }
        try await session.warm()
        let home = try await session.call(15_000, "首页") { try $0.homeContent(filter: true) }
        let search = try await session.call(15_000, "搜索") { try $0.searchContent(key: "离线", quick: false, pg: "1") }
        let detail = try await session.call(15_000, "详情") { try $0.detailContent(ids: ["offline-1"]) }
        let play = try await session.call(15_000, "播放") { try $0.playerContent(flag: "offline", id: "episode-1", vipFlags: []) }
        XCTAssertTrue(home.contains("示例分类"))
        XCTAssertTrue(search.contains("offline-1"))
        XCTAssertTrue(detail.contains("episode-1"))
        XCTAssertTrue(play.contains("media.example.invalid"))
    }
    #endif

    func testErrorsAndUnsupportedAPIs() throws {
        for invalid in ["html", "{}", #"{"result":null}"#, #"{"error":"失败","result":{}}"#, #"{"errorCode":"embedded_request"}"#] {
            XCTAssertThrowsError(try LocalJarHost.decode(invalid))
        }
        XCTAssertFalse(LocalJarHost.shared.supportsParsers)
        #if targetEnvironment(simulator)
        XCTAssertFalse(LocalJarHost.isAvailable)
        XCTAssertTrue(LocalJarHost.statusText.contains("模拟器"))
        #endif
    }

    func testCancelUsesMatchingRequestAndDiscardsLateReply() throws {
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let done = expectation(description: "late response discarded")
        var request: String?
        let host = LocalJarHost(directory: directory) { raw in
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            if input["command"] as? String == "cancel" {
                XCTAssertNotNil(request)
                XCTAssertEqual(input["request"] as? String, request)
                release.signal()
            } else if (input["params"] as? [String: Any])?.isEmpty == true {
                request = input["request"] as? String
                entered.signal()
                _ = release.wait(timeout: .now() + 3)
            }
            return #"{"result":"ok"}"#
        }
        let spider = try make(host, JarFixture.Stub { _ in JarFixture.jar() })
        try spider.start(ext: "")
        DispatchQueue.global().async {
            do { _ = try spider.homeContent(filter: true); XCTFail("late result accepted") }
            catch { XCTAssertTrue(error is CancellationError) }
            done.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        spider.interrupt()
        wait(for: [done], timeout: 2)
        spider.resume()
        XCTAssertEqual(try spider.detailContent(ids: ["1"]), "ok")
    }
}

extension LocalJarTests {
    private static let noEndpoint = #"{"errorCode":"plugin_crash","error":"java.lang.IllegalArgumentException: Expected URL scheme 'http' or 'https' but no scheme was found for secret..."}"#
    private static let page = #"{"result":{"list":[{"vod_id":"1","vod_name":"test"}]}}"#

    func testBrokenEndpointReopensOnlyOneSourceAndPinsPlayingProxy() throws {
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        var sessions = [String: String](), calls = [String]()
        var repaired: String?
        var runtime: String?
        let host = LocalJarHost(directory: directory, splitHome: true) { text in
            let input = try XCTUnwrap(LenientJson.objectOrNull(text))
            let params = try XCTUnwrap(input.optJSONObject("params"))
            let key = input.string("key"), session = input.string("session")
            if runtime == nil { runtime = input.string("runtime") }
            XCTAssertEqual(input.string("runtime"), runtime)
            if params.has("_warm") { sessions[key] = session; return #"{"result":{}}"# }
            if key == "other" {
                XCTAssertEqual(session, sessions[key])
                return Self.page
            }
            if params.has("play") { return #"{"result":{"url":"proxy://do=live","parse":0}}"# }
            if params.has("proxy") {
                XCTAssertEqual(session, sessions[key])
                return #"{"result":{"status":200,"type":"video/mp2t","body":"AQI="}}"#
            }
            if params.has("_homeOnly") {
                XCTAssertNotEqual(session, sessions[key])
                repaired = session
                calls.append("reopen")
                return Self.page
            }
            XCTAssertTrue(params.has("ids"))
            if session == sessions[key] { calls.append("broken"); return Self.noEndpoint }
            XCTAssertEqual(session, repaired)
            calls.append(params.string("ids"))
            return Self.page
        }
        let http = JarFixture.Stub { _ in JarFixture.jar() }
        let main = try make(host, http)
        let other = TVBoxSite(key: "other", name: "other", type: 3, api: site.api, ext: site.ext)
        let sibling = try host.spider(site: other, jar: config.spider, repo: repo, http: http, uid: "sibling", port: { 9978 })
        try main.start(ext: "")
        try sibling.start(ext: "")
        _ = try main.playerContent(flag: "default", id: "1", vipFlags: [])
        _ = try main.detailContent(ids: ["episode"])
        _ = try main.detailContent(ids: ["next"])
        _ = try sibling.detailContent(ids: ["other"])
        XCTAssertNotNil(try main.proxyLocal(["do": "live"]))
        XCTAssertEqual(calls, ["broken", "reopen", "episode", "next"])
        XCTAssertEqual(http.requests.count, 1)
    }

    func testRepeatedFailureStopsDuringCooldownAndThenRecovers() throws {
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        var time = 0.0, calls = [String]()
        let host = LocalJarHost(directory: directory, splitHome: true) { text in
            let input = try XCTUnwrap(LenientJson.objectOrNull(text))
            let p = try XCTUnwrap(input.optJSONObject("params"))
            if p.has("_warm") { return #"{"result":{}}"# }
            if p.has("_homeOnly") { calls.append("home"); return Self.page }
            calls.append("detail")
            return calls.count <= 3 ? Self.noEndpoint : Self.page
        }
        let spider = try LocalJarSpider(host, repo, site, config.spider, JarFixture.Stub { _ in JarFixture.jar() },
                                        "u", { 9978 }, now: { time })
        try spider.start(ext: "")
        XCTAssertThrowsError(try spider.detailContent(ids: ["bad"])) { error in
            XCTAssertEqual(error as? TVBoxError, LocalJarHost.missingEndpoint)
            XCTAssertFalse(error.localizedDescription.contains("secret"))
        }
        for i in 0..<25 { XCTAssertThrowsError(try spider.detailContent(ids: [String(i)])) }
        XCTAssertEqual(calls, ["detail", "home", "detail"])
        time = 13
        _ = try spider.detailContent(ids: ["next"])
        XCTAssertEqual(calls.count, 4)
    }

    func testHomeRetriesOnceButDenialsLoginCancellationAndPlaybackDoNotReplay() throws {
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        var calls = 0, reply = Self.noEndpoint
        let host = LocalJarHost(directory: directory, splitHome: true) { _ in
            calls += 1
            return calls == 1 || calls == 3 ? Self.page : reply
        }
        let spider = try make(host, JarFixture.Stub { _ in JarFixture.jar() })
        try spider.start(ext: "")
        _ = try spider.homeContent(filter: true)
        XCTAssertEqual(calls, 3)
        XCTAssertThrowsError(try spider.playerContent(flag: "line", id: "1", vipFlags: []))
        XCTAssertThrowsError(try spider.action("login"))
        XCTAssertEqual(calls, 5)
        for denial in [#"{"errorCode":"source_http","status":403,"error":"HTTP 403"}"#,
                       #"{"errorCode":"cloud_login_required"}"#, #"{"errorCode":"cancelled"}"#,
                       #"{"errorCode":"source_timeout"}"#, #"{"errorCode":"source_empty"}"#] {
            reply = denial
            let before = calls
            XCTAssertThrowsError(try spider.detailContent(ids: ["1"]))
            XCTAssertEqual(calls, before + 1)
        }
    }
}

extension LocalJarTests {
    func testRecoveryUsesOriginalDeadlineAndCannotReplayAfterRevocation() throws {
        for revoke in [false, true] {
            LocalJarAuthorization.setAllowed(true, for: id, config: config)
            var time = 0.0, calls = 0
            let host = LocalJarHost(directory: directory, splitHome: true) { text in
                calls += 1
                if calls == 1 { return Self.page }
                if calls == 2 { time += 1; return Self.noEndpoint }
                XCTAssertEqual(calls, 3)
                let input = try XCTUnwrap(LenientJson.objectOrNull(text))
                XCTAssertEqual(J.int(input["deadline"]), LocalJarOperation.request.seconds(self.site) - 1)
                if revoke { LocalJarAuthorization.setAllowed(false, for: self.id, config: self.config) }
                else { time += 30 }
                return Self.page
            }
            let spider = try LocalJarSpider(host, repo, site, config.spider, JarFixture.Stub { _ in JarFixture.jar() },
                                            "u", { 9978 }, now: { time })
            try spider.start(ext: "")
            XCTAssertThrowsError(try spider.detailContent(ids: ["test"]))
            XCTAssertEqual(calls, 3)
        }
    }
}

extension LocalJarTests {
    func testChangedRememberedJarIsBlockedBeforeVMOrPlugin() throws {
        let startup = JarVMStartup { XCTFail("unexpected Java startup"); return true }
        let host = LocalJarHost(directory: directory, startup: startup) { _ in XCTFail("unexpected plugin"); return "" }
        let http = JarFixture.Stub { _ in JarFixture.jar() }
        LocalJarAuthorization.setAllowed(true, for: id, config: config, remember: true)
        let old = directory.appendingPathComponent(String(repeating: "a", count: 64) + ".jar")
        try LocalJarAuthorization.verify(repo, source: config.spider, file: old)
        let spider = try make(host, http)
        XCTAssertTrue(startup.isIdle)
        XCTAssertTrue(http.requests.isEmpty)
        XCTAssertThrowsError(try spider.start(ext: ""))
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertTrue(startup.isIdle)
        XCTAssertFalse(LocalJarAuthorization.isAllowed(id, config: config))
        XCTAssertTrue(LocalJarAuthorization.requiresConfirmation(id, config: config))
    }

    func testRememberedGrantOnlyStartsVMOnExplicitUseAfterDownload() throws {
        let downloaded = DispatchSemaphore(value: 0)
        let startup = JarVMStartup {
            XCTAssertEqual(downloaded.wait(timeout: .now()), .success)
            return true
        }
        let http = JarFixture.Stub { _ in downloaded.signal(); return JarFixture.jar() }
        var calls = 0
        let host = LocalJarHost(directory: directory, startup: startup) { _ in
            calls += 1
            return #"{"result":{}}"#
        }
        LocalJarAuthorization.setAllowed(true, for: id, config: config, remember: true)
        XCTAssertTrue(LocalJarAuthorization.isRemembered(id, config: config))
        let spider = try make(host, http)
        XCTAssertTrue(startup.isIdle)
        XCTAssertTrue(http.requests.isEmpty)
        try spider.start(ext: "")
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(LocalJarAuthorization.isRemembered(id, config: config))
    }
}
