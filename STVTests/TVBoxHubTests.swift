import XCTest
@testable import STV

/// State of the TVBox page: identities, groups and late answers.
@MainActor
final class TVBoxHubTests: XCTestCase {
    private func item(_ id: String, _ title: String) -> VodItem { VodItem(uid: "u", vodId: id, title: title, cover: "", remark: "") }

    /// Puts one config into the app's engine and returns the uid of its first live list.
    private func useLive(_ text: String) async throws -> String {
        await TVBoxStore.shared.ready()
        guard case .config(let c) = try TVBoxConfig.parse(text, "https://h.example/c.json") else { throw TVBoxError("not a config") }
        let repo = RepoRuntime("hub-test", "测试", c, trusted: false, allowPrivate: false)
        TVBoxStore.engine.setRepos([repo], active: repo.id)
        return try XCTUnwrap(repo.lives.first?.uid)
    }

    override func tearDown() async throws {
        TVBoxStore.engine.setRepos([], active: "")
        try await super.tearDown()
    }

    func testSourceChoicesSurviveRelaunchPerSubscriptionWithoutGrantingAccess() throws {
        let config = TVBoxConfig(sites: [
            TVBoxSite(key: "jar", name: "脚本", type: 3, api: "csp_Demo"),
            TVBoxSite(key: "cms", name: "采集", type: 1, api: "https://cms.example/api")
        ], lives: [TVBoxLive(name: "频道", url: "https://live.example/list.m3u"), TVBoxLive(name: "脚本", api: "csp_Live")])
        let a = TVBoxRepo(RepoRecord(id: "a", name: "A", url: "", trust: .trusted), config)
        let b = TVBoxRepo(RepoRecord(id: "b", name: "B", url: "", trust: .trusted), config)
        var state = TVBoxState()
        state.lastSite = [a.id: a.sites[0].uid, b.id: b.sites[1].uid]
        state.lastLive = [a.id: a.lives[1].uid]
        let restored = TVBoxState.fromJSON(try XCTUnwrap(LenientJson.objectOrNull(state.toJSON().toString())))
        XCTAssertEqual(a.preferredSite(in: a.sites, state: restored), a.sites[0])
        XCTAssertNotNil(a.block(.jar))
        XCTAssertEqual(a.preferredLive(in: a.lives, state: restored), a.lives[1])
        XCTAssertEqual(b.preferredSite(in: b.sites, state: restored), b.sites[1])
        XCTAssertEqual(b.preferredLive(in: b.lives, state: restored), b.lives[0])
        XCTAssertEqual(a.preferredSite(in: [a.sites[1]], state: restored), a.sites[1])
        XCTAssertEqual(a.preferredLive(in: [a.lives[0]], state: restored), a.lives[0])
        XCTAssertNil(a.preferredSite(in: [], state: restored))
        XCTAssertEqual(a.preferredSite(in: a.sites, state: TVBoxState()), a.sites[1])
    }

    func testMigratedChoiceUsesOnlyVisibleAliases() {
        let config = TVBoxConfig(sites: [
            TVBoxSite(key: "a", name: "默认", type: 1, api: "https://a.example/api"),
            TVBoxSite(key: "b", name: "新名称", type: 1, api: "https://b.example/api")
        ])
        let repo = TVBoxRepo(RepoRecord(id: "m", name: "旧订阅", url: ""), config)
        var state = TVBoxState()
        state.lastSite[repo.id] = "legacy"
        XCTAssertEqual(repo.preferredSite(in: repo.sites, state: state), repo.sites[0])
        state.aliases["legacy"] = repo.sites[1].uid
        XCTAssertEqual(repo.preferredSite(in: repo.sites, state: state), repo.sites[1])
        XCTAssertEqual(repo.preferredSite(in: [repo.sites[0]], state: state), repo.sites[0])
    }

    func testCardsNeverShareAnIdentity() {
        var seen = Set<String>()
        let cells = VodCell.unique([item("1", "a"), item("1", "a"), item("1", "b"), item("2", "a")], &seen)
        XCTAssertEqual(cells.map(\.item.title), ["a", "b", "a"])
        XCTAssertEqual(Set(cells.map(\.id)).count, cells.count)
        XCTAssertTrue(VodCell.unique([item("2", "a")], &seen).isEmpty)
    }

    func testLiveGroupsNamedLikeTheBuiltInOnes() async throws {
        let uid = try await useLive(#"{"lives":[{"name":"L","groups":[{"name":"全部","channel":[{"name":"A","urls":["http://h.example/1"]}]},{"name":"收藏","channel":[{"name":"B","urls":["http://h.example/2"]},{"name":"A","urls":["http://h.example/3"]}]},{"name":"锁","pass":"1","channel":[{"name":"C","urls":["http://h.example/4"]}]}]}]}"#)
        let pane = LivePane(uid)
        await pane.reload()
        XCTAssertNil(pane.error)
        XCTAssertEqual(pane.tabs, [.all, .favorites, .group("全部"), .group("收藏"), .group("锁")])
        XCTAssertEqual(pane.shown.map(\.number), [1, 2, 3], "channels of a locked group are not numbered")
        XCTAssertEqual(Array(pane.locked.keys), ["锁"])
        XCTAssertEqual(Set(pane.shown.map(\.id)).count, 3)
        pane.select(.group("收藏"))
        XCTAssertEqual(pane.shown.map(\.channel.name), ["B", "A"])
        pane.query = "a"
        XCTAssertEqual(pane.shown.map(\.number), [1, 3], "a search looks at every open group")
    }

    /// A tap leaves the channel's identity for the player, which finds it again in a list that changed meanwhile.
    func testChannelsOpenByTheirKey() async throws {
        let uid = try await useLive(#"{"lives":[{"name":"L","groups":[{"name":"g","channel":[{"name":"B","urls":["http://h.example/1"]},{"name":"A","urls":["http://h.example/2"]},{"name":"A","urls":["http://h.example/3"]}]}]}]}"#)
        let pane = LivePane(uid)
        await pane.reload()
        // Identical names in a group merge into a single channel with multiple lines.
        XCTAssertEqual(pane.shown.map(\.channel.name), ["B", "A"])
        let second = try XCTUnwrap(pane.shown.last)
        XCTAssertEqual(second.channel.urls, ["http://h.example/2", "http://h.example/3"])
        let ref = try XCTUnwrap(TVBoxStore.engine.live(uid))
        let series = TVBoxStore.shared.liveSeries(TVBoxLiveRef(uid: uid, live: ref.live))
        pane.open(second, in: series)
        let key = try XCTUnwrap(LiveHooks.lastChannel(series))
        XCTAssertEqual(key, ChannelKey(group: "g", name: "A", url: "http://h.example/2"))
        let reordered = [HGEpisode(ep: 1, vid: "x#0", duration: 0, title: "A", page: "g", media: #"{"urls":["http://h.example/2"]}"#),
                         HGEpisode(ep: 2, vid: "x#1", duration: 0, title: "A", page: "g", media: #"{"urls":["http://h.example/1"]}"#)]
        XCTAssertEqual(key.index(in: reordered), 0)
    }

    func testListsOfSitesThatAreGoneReportIt() async {
        await TVBoxStore.shared.ready()
        let feed = VodFeed("no-such-site", FeedKey(tid: "1"))
        XCTAssertTrue(feed.loading, "a new page opens on its skeleton")
        await feed.reload()
        XCTAssertFalse(feed.loading)
        XCTAssertNotNil(feed.error)
        XCTAssertTrue(feed.cells.isEmpty)
        feed.more()
        XCTAssertFalse(feed.loading, "a failed list waits for the user")
    }

    func testCachedJarCategoryAppearsWhileHomeIsStalledAndLeavesOneSlotFree() async throws {
        struct NoAccounts: JarQuarkVault.Storage {
            func read(_ scope: JarQuarkVault.Scope) -> Data? { nil }
            func write(_ data: Data, to scope: JarQuarkVault.Scope) { XCTFail("Unexpected login") }
            func remove(_ scope: JarQuarkVault.Scope) {}
            func jars(_ service: String) -> [String] { [] }
        }
        let id = UUID().uuidString, uid = TVBoxConfig.siteUid(id, "a")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let cacheDir = root.appendingPathComponent("cache")
        let prefs = try XCTUnwrap(UserDefaults(suiteName: id))
        defer {
            try? FileManager.default.removeItem(at: root)
            prefs.removePersistentDomain(forName: id)
        }
        let raw = #"{"spider":"clan://localhost/local.jar","sites":[{"key":"a","type":3,"api":"csp_Offline","filterable":1}]}"#
        guard case .config(let config) = try TVBoxConfig.parse(raw, "clan://localhost/c.json") else { return XCTFail() }
        let home = #"{"class":[{"type_id":"1","type_name":"分类"}],"filters":{"1":[{"key":"year","init":"2024","value":[{"n":"2024","v":"2024"}]}]}}"#
        let old = TVBoxCache(cacheDir)
        old.put(uid, "home", home)
        old.put(uid, "cat|1|year=2024", #"{"list":[{"vod_id":"a","vod_name":"缓存"}]}"#)
        // Reopen the cache with two stale files, as after relaunch.
        for file in try FileManager.default.contentsOfDirectory(at: cacheDir.appendingPathComponent(uid), includingPropertiesForKeys: nil) {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file.path)
        }
        try JarFixture.jar().write(to: root.appendingPathComponent("local.jar"))
        let release = DispatchSemaphore(value: 0)
        let started = expectation(description: "Home entered the offline adapter")
        let vault = JarQuarkVault(storage: NoAccounts(), defaults: prefs)
        let host = LocalJarHost(directory: root.appendingPathComponent("runtime"), vault: vault) { raw in
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            if input["command"] as? String == "cancel" { release.signal(); return #"{"result":{}}"# }
            let params = try XCTUnwrap(input["params"] as? [String: Any])
            if params["_warm"] != nil { return #"{"result":{}}"# }
            if params["t"] != nil { return #"{"result":{"list":[{"vod_id":"b","vod_name":"刷新"}]}}"# }
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            return #"{"result":\#(home)}"#
        }
        let net = TVBoxNet(root)
        let engine = TVBoxEngine(net, platform: {
            TVBoxPlatform(js: nil, python: nil, jar: host, sniffer: WebSniffer(ownPort: { 9978 }),
                          jsAsset: { _ in nil }, makeHost: { key, http, port in
                ScriptHost(siteKey: key, http: http, storage: FileScriptStorage(dir: root), proxyPort: port)
            })
        }, cache: TVBoxCache(cacheDir), scripts: root, epgDir: root, startProxy: { _ in 9978 })
        defer {
            release.signal()
            engine.shutdown()
            net.close()
            LocalJarAuthorization.setAllowed(false, for: id, config: config)
        }
        engine.setRepos([RepoRuntime(id, "离线", config, trusted: true, allowPrivate: false, local: true)], active: id)
        let denied = await engine.cachedJarCategory(uid, "1", ["year": "2024"])
        XCTAssertNil(denied)
        LocalJarAuthorization.setAllowed(true, for: id, config: config)
        let miss = await engine.cachedJarCategory(uid, "1", ["year": "2023"])
        XCTAssertNil(miss)
        let hub = TVBoxHubModel(engine: engine)
        let pane = hub.site(uid, "stamp")
        hub.activateSite(pane)
        await fulfillment(of: [started], timeout: 3)
        for _ in 0..<100 where pane.category.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(pane.category, "1")
        let feed = pane.feed(FeedKey(tid: "1", extend: pane.picked("1")))
        XCTAssertEqual(feed.cells.map(\.item.title), ["缓存"])
        feed.ensure()
        feed.more()
        try await Task.sleep(nanoseconds: 50_000_000)
        try await host.operations.run(interactive: true) {}
        XCTAssertTrue(pane.loading, "The second native slot was free before home completed")
        release.signal()
        for _ in 0..<200 where feed.loading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(feed.error)
        XCTAssertEqual(feed.cells.map(\.item.title), ["刷新"])
    }

    func testSearchScopesAndClears() {
        let s = VodSearch()
        s.scope(true, query: "", current: "a", searchable: [])
        XCTAssertTrue(s.all)
        XCTAssertFalse(s.active)
        s.submit(" 山 ", current: "a", searchable: [])
        XCTAssertEqual(s.submitted, "山")
        XCTAssertFalse(s.loading, "nothing to ask")
        let before = s.clears
        s.clear()
        XCTAssertFalse(s.active)
        XCTAssertEqual(s.clears, before + 1)
    }
}
